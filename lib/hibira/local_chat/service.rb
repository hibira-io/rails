# frozen_string_literal: true

module Hibira
  module LocalChat
    # Chat operations on your database, as one user sees them. The
    # controller calls these; so can your own code:
    #
    #   Hibira::LocalChat::Chat.new(user_id: user.id).system_message(conversation_id, "Order shipped")
    #
    # Each change runs in one transaction: it bumps the conversation's rev
    # (and last_seq for a new message) with a conditional UPDATE first, which
    # takes the row lock on PostgreSQL/MySQL and the write lock on SQLite,
    # then writes the rows and the outbox hints. Hints never carry text.
    class Chat
      attr_reader :user_id, :tenant_id, :controller
      attr_accessor :identity

      Replay = Class.new(StandardError) do
        attr_reader :record

        def initialize(record)
          @record = record
          super("replay")
        end
      end

      def initialize(user_id:, tenant_id: nil, controller: nil, identity: nil)
        @user_id = user_id.to_s
        @tenant_id = tenant_id.presence&.to_s
        @controller = controller
        @identity = identity || { id: @user_id, name: @user_id }
      end

      def config = LocalChat.config

      # -- lookups -----------------------------------------------------

      def users(ids)
        ids = ids.compact.map(&:to_s).reject(&:empty?).uniq.sort
        return {} if ids.empty?

        config.users.call(ids, controller).transform_keys(&:to_s)
      end

      def allow!(action, conversation = nil, message = nil)
        policy = config.policy
        raise LocalChat.forbidden if policy && !policy.call(controller, action, conversation, message)
      end

      def conversations_scope = Conversation.where(tenant_id: tenant_id)

      # The user's current membership, or 404 (never 403: IDs can't be probed).
      def membership(conversation_id)
        Member.joins(:conversation).includes(:conversation)
              .where(conversation_id: conversation_id.to_s, user_id: user_id, left_at: nil)
              .where(LocalChat.table("conversations") => { tenant_id: tenant_id })
              .first || raise(LocalChat.not_found)
      end

      def member?(conversation_id)
        membership(conversation_id)
        true
      rescue Error
        false
      end

      def transaction(&) = Record.transaction(requires_new: true, &)

      def bump(conversation_id, message: false, at: nil)
        table = Conversation.connection.quote_table_name(Conversation.table_name)
        sets = ["rev = rev + 1"]
        binds = []
        if message
          sets << "last_seq = last_seq + 1" << "last_message_at = ?"
          binds << (at || Time.current)
        end
        sql = Conversation.sanitize_sql_array(["UPDATE #{table} SET #{sets.join(', ')} WHERE id = ?", *binds, conversation_id])
        Conversation.connection.exec_update(sql, "Hibira chat bump")
        Conversation.where(id: conversation_id).pick(:rev, :last_seq)
      end

      def hint_members(conversation_id, event, payload)
        Member.where(conversation_id: conversation_id, left_at: nil).pluck(:user_id).each do |uid|
          Outbox.enqueue(LocalChat.user_channel(uid), event, payload)
        end
      end

      # -- validation --------------------------------------------------

      def text!(value, required: true)
        value = "" if value.nil?
        raise LocalChat.invalid("text", "text must be a string.") unless value.is_a?(String)
        raise LocalChat.invalid("text", "text is required.") if required && value.strip.empty?
        if value.length > config.max_text
          raise LocalChat.invalid("text", "text may have at most #{config.max_text} characters.")
        end

        value
      end

      def metadata!(value)
        return nil if value.nil?
        raise LocalChat.invalid("metadata", "metadata must be an object.") unless value.is_a?(Hash)
        if value.to_json.bytesize > config.max_metadata_bytes
          raise LocalChat.invalid("metadata", "metadata may have at most #{config.max_metadata_bytes} bytes.")
        end

        value
      end

      def user_ids!(value, name = "members")
        unless value.is_a?(Array) && value.all? { |v| v.is_a?(String) || v.is_a?(Integer) }
          raise LocalChat.invalid(name, "#{name} must be a list of user IDs.")
        end

        value.map(&:to_s).each_with_object([]) do |s, ids|
          raise LocalChat.invalid(name, "User IDs have 1 to 64 characters.") if s.empty? || s.length > 64

          ids << s unless s == user_id || ids.include?(s)
        end
      end

      def known!(ids, name = "members")
        found = users(ids)
        unknown = ids.reject { |i| found.key?(i) }
        raise LocalChat.invalid(name, "Unknown user ID(s): #{unknown.first(10).join(', ')}") if unknown.any?

        found
      end

      def blocked?(a, b)
        Block.where(user_id: a, blocked_id: b).or(Block.where(user_id: b, blocked_id: a)).exists?
      end

      # -- conversations -----------------------------------------------

      def create_conversation(data)
        type = data["type"]
        raise LocalChat.invalid("type", 'type must be "direct" or "group".') unless %w[direct group].include?(type)

        others = user_ids!(data.fetch("members", []))
        allow!("create")
        return create_direct(others, data) if type == "direct"

        if others.size + 1 > config.max_members
          raise LocalChat.invalid("members", "A conversation has at most #{config.max_members} members.")
        end

        known!(others)
        title = data["title"]
        unless title.nil? || (title.is_a?(String) && title.length <= 200)
          raise LocalChat.invalid("title", "title is a string of at most 200 characters.")
        end

        visibility = data.fetch("visibility", "private")
        unless %w[private public].include?(visibility)
          raise LocalChat.invalid("visibility", 'visibility must be "private" or "public".')
        end

        conv = nil
        transaction do
          now = Time.current
          conv = Conversation.create!(type: "group", title: title, visibility: visibility, tenant_id: tenant_id,
                                      created_by: user_id, metadata: metadata!(data["metadata"]),
                                      last_seq: 0, rev: 0, created_at: now, updated_at: now)
          rows = [{ user_id: user_id, role: "owner" }] + others.map { |u| { user_id: u, role: "member" } }
          rows.each do |r|
            Member.create!(conversation_id: conv.id, last_read_seq: 0, joined_at: now, **r)
            Outbox.enqueue(LocalChat.user_channel(r[:user_id]), "conversation", { id: conv.id, rev: 0 })
          end
        end
        [conv, true]
      end

      def create_direct(others, data)
        raise LocalChat.invalid("members", "A direct conversation has exactly one other member.") unless others.size == 1

        other = others.first
        known!(others)
        raise LocalChat.forbidden("You can't message this person.") if blocked?(user_id, other)

        pair = [user_id, other].sort
        key = "#{tenant_id}|#{pair[0]}|#{pair[1]}"
        existing = conversations_scope.find_by(direct_key: key)
        if existing
          rejoin(existing)
          return [existing, false]
        end

        conv = nil
        transaction do
          now = Time.current
          conv = Conversation.create!(type: "direct", direct_key: key, tenant_id: tenant_id, created_by: user_id,
                                      visibility: "private", metadata: metadata!(data["metadata"]),
                                      last_seq: 0, rev: 0, created_at: now, updated_at: now)
          pair.each do |uid|
            Member.create!(conversation_id: conv.id, user_id: uid, role: "member", last_read_seq: 0, joined_at: now)
            Outbox.enqueue(LocalChat.user_channel(uid), "conversation", { id: conv.id, rev: 0 })
          end
        end
        [conv, true]
      rescue ActiveRecord::RecordNotUnique
        existing = conversations_scope.find_by(direct_key: key) or raise
        rejoin(existing)
        [existing, false]
      end

      def rejoin(conv)
        Member.where(conversation_id: conv.id, user_id: user_id).where.not(left_at: nil)
              .update_all(left_at: nil, joined_at: Time.current)
      end

      def with_unread(scope)
        messages = LocalChat.table("messages")
        members = LocalChat.table("conversation_members")
        q = Member.connection
        sub = "(SELECT COUNT(*) FROM #{q.quote_table_name(messages)} m WHERE m.conversation_id = " \
              "#{q.quote_table_name(members)}.conversation_id AND m.seq > #{q.quote_table_name(members)}.last_read_seq " \
              "AND m.kind = 'text' AND m.deleted_at IS NULL AND (m.sender_id IS NULL OR m.sender_id <> #{q.quote(user_id)}))"
        scope.select("#{q.quote_table_name(members)}.*, #{sub} AS unread_count")
      end

      def list_conversations(cursor: nil, limit: 50, archived: false)
        limit = limit.to_i.clamp(1, 100)
        convs = LocalChat.table("conversations")
        q = Member.connection
        activity = "COALESCE(#{q.quote_table_name(convs)}.last_message_at, #{q.quote_table_name(convs)}.created_at)"
        scope = Member.joins(:conversation).includes(:conversation)
                      .where(user_id: user_id, left_at: nil)
                      .where(convs => { tenant_id: tenant_id })
        scope = archived ? scope.where.not(archived_at: nil) : scope.where(archived_at: nil)
        if cursor.present?
          stamp, cid = cursor.to_s.split("~", 2)
          at = begin
            Time.iso8601(stamp.to_s)
          rescue ArgumentError
            nil
          end
          raise LocalChat.invalid("cursor", "Unknown cursor.") if at.nil? || cid.nil?

          scope = scope.where("#{activity} < ? OR (#{activity} = ? AND #{q.quote_table_name(convs)}.id < ?)", at, at, cid)
        end
        rows = with_unread(scope).select("#{activity} AS activity_at")
                                 .order(Arel.sql("#{activity} DESC, #{q.quote_table_name(convs)}.id DESC"))
                                 .limit(limit + 1).to_a
        next_cursor = nil
        if rows.size > limit
          rows = rows.first(limit)
          last = rows.last
          at = last.conversation.last_message_at || last.conversation.created_at
          next_cursor = "#{LocalChat.iso(at)}~#{last.conversation_id}"
        end
        [rows, next_cursor]
      end

      def get_conversation(conversation_id)
        member = membership(conversation_id)
        allow!("view", member.conversation)
        with_unread(Member.includes(:conversation).where(id: member.id)).first
      end

      def update_conversation(conversation_id, data)
        member = membership(conversation_id)
        conv = member.conversation
        shared = data.slice("title", "metadata")
        if shared.any?
          raise LocalChat.forbidden("Direct conversations have no title.") if conv.type == "direct" && shared.key?("title")
          unless MANAGERS.include?(member.role)
            raise LocalChat.forbidden("Only owners and admins can change the conversation.")
          end

          allow!("update", conv)
          title = shared["title"]
          if shared.key?("title") && !(title.nil? || (title.is_a?(String) && title.length <= 200))
            raise LocalChat.invalid("title", "title is a string of at most 200 characters.")
          end
          shared["metadata"] = metadata!(shared["metadata"]) if shared.key?("metadata")
        end
        own = {}
        if data.key?("muted_until")
          value = data["muted_until"]
          at = value.is_a?(String) ? (Time.iso8601(value) rescue nil) : nil # rubocop:disable Style/RescueModifier
          raise LocalChat.invalid("muted_until", "muted_until is an ISO 8601 time or null.") if !value.nil? && at.nil?

          own[:muted_until] = at
        end
        if data.key?("archived")
          raise LocalChat.invalid("archived", "archived is true or false.") unless [true, false].include?(data["archived"])

          own[:archived_at] = data["archived"] ? Time.current : nil
        end
        transaction do
          if shared.any?
            rev, = bump(conv.id)
            Conversation.where(id: conv.id).update_all(shared.merge("updated_at" => Time.current))
            hint_members(conv.id, "conversation", { id: conv.id, rev: rev })
          end
          if own.any?
            Member.where(id: member.id).update_all(own)
            Outbox.enqueue(LocalChat.user_channel(user_id), "conversation", { id: conv.id, rev: conv.rev })
          end
        end
        get_conversation(conv.id)
      end

      # -- members -----------------------------------------------------

      def list_members(conversation_id)
        member = membership(conversation_id)
        allow!("view", member.conversation)
        Member.where(conversation_id: member.conversation_id, left_at: nil).order(:joined_at, :id).to_a
      end

      def add_member(conversation_id, data)
        uid = data["user_id"]
        unless (uid.is_a?(String) || uid.is_a?(Integer)) && !uid.to_s.empty? && uid.to_s.length <= 64
          raise LocalChat.invalid("user_id", "user_id is required.")
        end

        uid = uid.to_s
        role = data.fetch("role", "member")
        raise LocalChat.invalid("role", 'role must be "admin" or "member".') unless %w[admin member].include?(role)

        if uid == user_id
          conv = conversations_scope.find_by(id: conversation_id.to_s, type: "group", visibility: "public")
          unless conv
            return membership(conversation_id) if member?(conversation_id)

            raise LocalChat.not_found
          end
          role = "member"
        else
          me = membership(conversation_id)
          conv = me.conversation
          raise LocalChat.forbidden("Direct conversations have two members.") if conv.type == "direct"
          raise LocalChat.forbidden("Only owners and admins can add members.") unless MANAGERS.include?(me.role)

          known!([uid], "user_id")
        end
        allow!("manage_members", conv)
        if Member.where(conversation_id: conv.id, left_at: nil).count >= config.max_members
          raise LocalChat.invalid("user_id", "A conversation has at most #{config.max_members} members.")
        end

        row = nil
        transaction do
          rev, = bump(conv.id)
          row = Member.find_or_initialize_by(conversation_id: conv.id, user_id: uid)
          if row.new_record?
            row.assign_attributes(role: role, last_read_seq: 0, joined_at: Time.current)
            row.save!
          elsif row.left_at
            row.update!(left_at: nil, role: role, joined_at: Time.current, archived_at: nil)
          end
          hint_members(conv.id, "conversation", { id: conv.id, rev: rev })
        end
        row
      end

      def remove_member(conversation_id, uid)
        me = membership(conversation_id)
        conv = me.conversation
        uid = uid.to_s
        if uid == user_id
          target = me
        else
          if conv.type == "direct" || !MANAGERS.include?(me.role)
            raise LocalChat.forbidden("Only owners and admins can remove members.")
          end

          target = Member.find_by(conversation_id: conv.id, user_id: uid, left_at: nil) or raise LocalChat.not_found("Member")
          raise LocalChat.forbidden("Admins can't remove the owner.") if target.role == "owner" && me.role != "owner"

          allow!("manage_members", conv)
        end
        transaction do
          rev, = bump(conv.id)
          Member.where(id: target.id).update_all(left_at: Time.current)
          if target.role == "owner"
            rest = Member.where(conversation_id: conv.id, left_at: nil).order(:joined_at, :id)
            heir = rest.find_by(role: "admin") || rest.first
            heir&.update_columns(role: "owner")
          end
          Outbox.enqueue(LocalChat.conversation_channel(conv.id), "member.removed", { user: uid })
          Outbox.enqueue(LocalChat.user_channel(uid), "conversation.removed", { id: conv.id })
          hint_members(conv.id, "conversation", { id: conv.id, rev: rev })
          Outbox.enqueue("user:#{uid}", Outbox::TERMINATE, {}) if config.terminate_removed
        end
      end

      # -- messages ----------------------------------------------------

      def messages(conversation_id, after: nil, since_rev: nil, before: nil, limit: 50)
        member = membership(conversation_id)
        allow!("view", member.conversation)
        limit = limit.to_i.clamp(1, 100)
        rev, last_seq = Conversation.where(id: member.conversation_id).pick(:rev, :last_seq)
        base = Message.where(conversation_id: member.conversation_id)
        out = { rev: rev, last_seq: last_seq }
        unless before.nil?
          rows = base.where(seq: ...before).order(seq: :desc).limit(limit + 1).to_a
          out[:has_more] = rows.size > limit
          out[:messages] = rows.first(limit).reverse
          return out
        end

        after = after.to_i
        rows = base.where("seq > ?", after).order(:seq).limit(limit + 1).to_a
        out[:has_more] = rows.size > limit
        out[:messages] = rows.first(limit)
        unless since_rev.nil?
          changes = base.where("seq <= ? AND rev > ?", after, since_rev).order(:rev).limit(101).to_a
          if changes.size > 100
            changes = changes.first(100)
            out[:rev] = changes.last.rev
          end
          out[:changes] = changes
        end
        out
      end

      def message(conversation_id, seq)
        member = membership(conversation_id)
        msg = Message.find_by(conversation_id: member.conversation_id, seq: seq) or raise LocalChat.not_found("Message")
        [member, msg]
      end

      def send_message(conversation_id, data)
        member = membership(conversation_id)
        conv = member.conversation
        attachment_ids = data["attachments"] || []
        unless attachment_ids.is_a?(Array) && attachment_ids.all?(String)
          raise LocalChat.invalid("attachments", "attachments is a list of attachment IDs.")
        end

        text = text!(data["text"], required: attachment_ids.empty?)
        client_id = data["client_id"]
        unless client_id.nil? || (client_id.is_a?(String) && !client_id.empty? && client_id.length <= 64)
          raise LocalChat.invalid("client_id", "client_id is a string of at most 64 characters.")
        end

        reply_to = data["reply_to"]
        unless reply_to.nil? || (reply_to.is_a?(Integer) && reply_to >= 1)
          raise LocalChat.invalid("reply_to", "reply_to is the seq of a message in this conversation.")
        end

        metadata = metadata!(data["metadata"])
        mentions = data["mentions"].present? ? user_ids!(data["mentions"], "mentions") : []
        allow!("send", conv)
        if client_id && (existing = Message.find_by(conversation_id: conv.id, sender_id: user_id, client_id: client_id))
          return [existing, false]
        end

        if conv.type == "direct"
          other = Member.where(conversation_id: conv.id).where.not(user_id: user_id).pick(:user_id)
          raise LocalChat.forbidden("You can't message this person.") if other && blocked?(user_id, other)
        end

        msg = nil
        transaction do
          now = Time.current
          rev, seq = bump(conv.id, message: true, at: now)
          if client_id && (existing = Message.find_by(conversation_id: conv.id, sender_id: user_id, client_id: client_id))
            raise Replay, existing
          end
          raise LocalChat.invalid("reply_to", "reply_to is the seq of an earlier message.") if reply_to && reply_to >= seq

          msg = Message.create!(conversation_id: conv.id, seq: seq, rev: rev, sender_id: user_id, kind: "text",
                                text: text, metadata: metadata, reply_to_seq: reply_to, client_id: client_id,
                                created_at: now)
          if attachment_ids.any?
            n = Attachment.where(id: attachment_ids, conversation_id: conv.id, uploader_id: user_id, message_id: nil)
                          .update_all(message_id: msg.id)
            raise LocalChat.invalid("attachments", "Unknown or already used attachment.") if n != attachment_ids.uniq.size
          end
          if mentions.any?
            valid = Member.where(conversation_id: conv.id, user_id: mentions, left_at: nil).pluck(:user_id)
            (mentions & valid).each { |u| Mention.create!(message_id: msg.id, user_id: u) }
          end
          Member.where(id: member.id).where("last_read_seq < ?", seq).update_all(last_read_seq: seq)
          Outbox.enqueue(LocalChat.conversation_channel(conv.id), "message", { seq: seq, from: user_id, rev: rev })
          hint_members(conv.id, "conversation", { id: conv.id, rev: rev })
        end
        [msg, true]
      rescue Replay => e
        [e.record, false]
      rescue ActiveRecord::RecordNotUnique
        raise unless client_id && (existing = Message.find_by(conversation_id: conv.id, sender_id: user_id, client_id: client_id))

        [existing, false]
      end

      # A system message (no sender, never unread). For your own code.
      def system_message(conversation_id, text, metadata: nil)
        conv = Conversation.find(conversation_id)
        msg = nil
        transaction do
          now = Time.current
          rev, seq = bump(conv.id, message: true, at: now)
          msg = Message.create!(conversation_id: conv.id, seq: seq, rev: rev, sender_id: nil, kind: "system",
                                text: text!(text), metadata: metadata, created_at: now)
          Outbox.enqueue(LocalChat.conversation_channel(conv.id), "message", { seq: seq, from: nil, rev: rev })
          hint_members(conv.id, "conversation", { id: conv.id, rev: rev })
        end
        msg
      end

      def edit(conversation_id, seq, data)
        member, msg = message(conversation_id, seq)
        raise LocalChat.forbidden("Only the sender can edit a message.") if msg.kind != "text" || msg.sender_id != user_id
        raise Error.new("conflict", "This message was deleted.") if msg.deleted_at

        text = text!(data["text"], required: !Attachment.exists?(message_id: msg.id))
        metadata = data.key?("metadata") ? metadata!(data["metadata"]) : msg.metadata
        allow!("edit", member.conversation, msg)
        transaction do
          rev, = bump(msg.conversation_id)
          n = Message.where(id: msg.id, deleted_at: nil)
                     .update_all(text: text, metadata: metadata, edited_at: Time.current, rev: rev)
          raise Error.new("conflict", "This message was deleted.") if n.zero?

          Outbox.enqueue(LocalChat.conversation_channel(msg.conversation_id), "message.updated", { seq: msg.seq, rev: rev })
        end
        msg.reload
      end

      def delete(conversation_id, seq)
        member, msg = message(conversation_id, seq)
        if msg.sender_id != user_id && !MANAGERS.include?(member.role)
          raise LocalChat.forbidden("Only the sender or an admin can delete a message.")
        end
        return msg if msg.deleted_at

        allow!("delete", member.conversation, msg)
        files = Attachment.where(message_id: msg.id).to_a
        transaction do
          rev, = bump(msg.conversation_id)
          n = Message.where(id: msg.id, deleted_at: nil).update_all(text: "", metadata: nil, deleted_at: Time.current, rev: rev)
          if n.positive?
            Reaction.where(message_id: msg.id).delete_all
            Mention.where(message_id: msg.id).delete_all
            Attachment.where(message_id: msg.id).delete_all
            Outbox.enqueue(LocalChat.conversation_channel(msg.conversation_id), "message.deleted", { seq: msg.seq, rev: rev })
          end
        end
        files.each { |f| f.file.purge_later if f.respond_to?(:file) && f.file.attached? }
        msg.reload
      end

      def react(conversation_id, seq, emoji, add: true)
        unless emoji.is_a?(String) && !emoji.strip.empty? && emoji.length <= 32
          raise LocalChat.invalid("emoji", "emoji is required (at most 32 characters).")
        end

        member, msg = message(conversation_id, seq)
        if msg.deleted_at
          raise Error.new("conflict", "This message was deleted.") if add

          return msg
        end
        allow!("react", member.conversation, msg)
        exists = Reaction.exists?(message_id: msg.id, user_id: user_id, emoji: emoji)
        return msg if exists == add

        begin
          transaction do
            rev, = bump(msg.conversation_id)
            if add
              Reaction.create!(message_id: msg.id, user_id: user_id, emoji: emoji, created_at: Time.current)
            elsif Reaction.where(message_id: msg.id, user_id: user_id, emoji: emoji).delete_all.zero?
              raise ActiveRecord::Rollback
            end
            Message.where(id: msg.id).update_all(rev: rev)
            Outbox.enqueue(LocalChat.conversation_channel(msg.conversation_id), "reaction", { seq: msg.seq, rev: rev })
          end
        rescue ActiveRecord::RecordNotUnique
          nil # this user, in another tab, got there first
        end
        msg.reload
      end

      def read(conversation_id, seq)
        raise LocalChat.invalid("seq", "seq is a message seq.") unless seq.is_a?(Integer) && seq >= 0

        member = membership(conversation_id)
        conv = member.conversation
        allow!("read", conv)
        seq = [seq, conv.last_seq].min
        transaction do
          moved = Member.where(id: member.id).where("last_read_seq < ?", seq).update_all(last_read_seq: seq)
          if moved.positive?
            Outbox.enqueue(LocalChat.conversation_channel(conv.id), "read", { user: user_id, seq: seq })
            Outbox.enqueue(LocalChat.user_channel(user_id), "conversation", { id: conv.id, rev: conv.rev })
          end
        end
        fresh = get_conversation(conv.id)
        [fresh.last_read_seq, fresh.unread_count.to_i]
      end

      def search(conversation_id, query, limit: 50)
        raise LocalChat.invalid("q", "q has at least 2 characters.") unless query.is_a?(String) && query.strip.length >= 2

        member = membership(conversation_id)
        allow!("view", member.conversation)
        pattern = "%#{Message.sanitize_sql_like(query.strip.downcase)}%"
        Message.where(conversation_id: member.conversation_id, deleted_at: nil)
               .where("LOWER(text) LIKE ?", pattern).order(seq: :desc).limit(limit.to_i.clamp(1, 100)).to_a
      end

      def typing(conversation_id, step: nil, socket_id: nil)
        member = membership(conversation_id)
        allow!("send", member.conversation)
        return unless Hibira.config.configured?

        payload = { from: user_id }
        payload[:step] = step if step.is_a?(String) && step.length.between?(1, 32)
        params = socket_id.present? ? { socket_id: socket_id } : {}
        Hibira.client.trigger(LocalChat.conversation_channel(member.conversation_id), "typing", payload, params)
      rescue ::Pusher::Error => e
        Rails.logger&.warn("hibira chat: typing hint failed (#{e.class})")
      end

      # -- attachments -------------------------------------------------

      def upload(conversation_id, file)
        member = membership(conversation_id)
        allow!("upload", member.conversation)
        unless file.respond_to?(:original_filename)
          raise LocalChat.invalid("file", 'Send the file as multipart/form-data field "file".')
        end
        unless Attachment.respond_to?(:has_one_attached)
          raise Error.new("error", "Attachments need Active Storage (bin/rails active_storage:install).", status: 501)
        end
        if file.size > config.max_upload_bytes
          raise Error.new("too_large", "Files may be at most #{config.max_upload_bytes} bytes.")
        end

        name = File.basename(file.original_filename.to_s)[0, 200].presence || "file"
        mime = Marcel::MimeType.for(file, name: name) || "application/octet-stream"
        if config.allowed_upload_types && !config.allowed_upload_types.include?(mime)
          raise LocalChat.invalid("file", "This file type is not allowed.")
        end

        att = Attachment.new(id: LocalChat.ulid, conversation_id: member.conversation_id, uploader_id: user_id,
                             name: name, mime: mime, size: file.size, created_at: Time.current)
        att.file.attach(io: file, filename: name, content_type: mime)
        att.disk = att.file.blob.service_name.to_s
        att.path = att.file.blob.key
        att.save!
        att
      end

      def attachment(id)
        att = Attachment.find_by(id: id.to_s)
        raise LocalChat.not_found("Attachment") if att.nil? || !member?(att.conversation_id)
        raise LocalChat.not_found("Attachment") if att.message_id.nil? && att.uploader_id != user_id

        allow!("download", att.conversation)
        att
      end
    end
  end
end
