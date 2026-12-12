# frozen_string_literal: true

module Hibira
  module LocalChat
    # JSON shapes of spec/openapi.yaml.
    module Serializer
      module_function

      def member(row, names)
        who = names[row.user_id] || {}
        {
          user_id: row.user_id, role: row.role, name: who[:name] || row.user_id, avatar_url: who[:avatar_url],
          last_read_seq: row.last_read_seq, joined_at: LocalChat.iso(row.joined_at)
        }
      end

      def conversations(chat, rows, with_members: true)
        ids = rows.map(&:conversation_id)
        members = with_members && ids.any? ? Member.where(conversation_id: ids, left_at: nil).order(:joined_at, :id).group_by(&:conversation_id) : {}
        names = chat.users(members.values.flatten.map(&:user_id))
        now = Time.current
        rows.map do |r|
          c = r.conversation
          item = {
            id: c.id, type: c.type, title: c.title, visibility: c.visibility, metadata: c.metadata,
            last_seq: c.last_seq, rev: c.rev, unread: r.try(:unread_count).to_i, last_read_seq: r.last_read_seq,
            last_message_at: LocalChat.iso(c.last_message_at), muted: !!(r.muted_until && r.muted_until > now),
            muted_until: LocalChat.iso(r.muted_until), archived: !r.archived_at.nil?, role: r.role,
            channel: LocalChat.conversation_channel(c.id), created_at: LocalChat.iso(c.created_at)
          }
          item[:members] = (members[c.id] || []).map { |m| member(m, names) } if with_members
          item
        end
      end

      def conversation(chat, row) = conversations(chat, [row]).first

      def attachment_url(att)
        prefix = LocalChat.config.route_prefix.to_s.delete_prefix("/").delete_suffix("/")
        "/#{prefix}/attachments/#{att.id}"
      end

      def attachment(att)
        { id: att.id, name: att.name, mime: att.mime, size: att.size, url: attachment_url(att) }
      end

      def messages(chat, rows)
        ids = rows.map(&:id)
        reactions = Hash.new { |h, k| h[k] = {} }
        attachments = Hash.new { |h, k| h[k] = [] }
        mentions = Hash.new { |h, k| h[k] = [] }
        if ids.any?
          Reaction.where(message_id: ids).order(:created_at, :id).each do |r|
            (reactions[r.message_id][r.emoji] ||= []) << r.user_id
          end
          Attachment.where(message_id: ids).order(:created_at, :id).each { |a| attachments[a.message_id] << attachment(a) }
          Mention.where(message_id: ids).order(:id).each { |m| mentions[m.message_id] << m.user_id }
        end
        names = chat.users(rows.map(&:sender_id))
        rows.map do |m|
          who = names[m.sender_id.to_s] || {}
          {
            id: m.id, seq: m.seq, rev: m.rev, sender: m.sender_id, name: who[:name] || m.sender_id.to_s,
            kind: m.kind, text: m.text.to_s, metadata: m.metadata, reply_to: m.reply_to_seq,
            forwarded_from: m.forwarded_from, client_id: m.client_id,
            reactions: reactions.key?(m.id) ? reactions[m.id] : {}, attachments: attachments.key?(m.id) ? attachments[m.id] : [],
            mentions: mentions.key?(m.id) ? mentions[m.id] : [],
            created_at: LocalChat.iso(m.created_at), edited_at: LocalChat.iso(m.edited_at), deleted_at: LocalChat.iso(m.deleted_at)
          }
        end
      end

      def message(chat, row) = messages(chat, [row]).first
    end
  end
end
