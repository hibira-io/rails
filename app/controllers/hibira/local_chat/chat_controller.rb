# frozen_string_literal: true

module Hibira
  module LocalChat
    # The JSON routes of the customer-managed chat spec (spec/openapi.yaml),
    # drawn under Hibira.config.local_chat.route_prefix when
    # config.local_chat.enabled is true. Inherits from your
    # ApplicationController (Hibira.config.parent_controller), so
    # current_user and your sign-in work as in the rest of your app.
    class ChatController < Hibira.config.parent_controller.constantize
      # Rails' CSRF check stays on for session users. It is left out only when
      # config.local_chat.authenticate signs the request in from its own
      # credentials (a bearer token), which browsers don't attach by themselves.
      # Declaring it again replaces the parent controller's check.
      if respond_to?(:protect_from_forgery)
        protect_from_forgery with: :exception, unless: :hibira_chat_token_user?
        rescue_from ActionController::InvalidAuthenticityToken do
          response.headers["X-Hibira-Chat-Spec"] = LocalChat::SPEC
          response.headers["Cache-Control"] = "no-store"
          render json: { error: { code: "forbidden", message: "CSRF check failed. Send the X-CSRF-Token header." } },
                 status: :forbidden
        end
      end

      around_action :hibira_chat_wrap

      def me
        identity = chat.identity.merge(id: chat.user_id)
        identity[:avatar_url] = identity[:avatar_url]
        render json: { user: identity, user_channel: LocalChat.user_channel(chat.user_id) }
      end

      def channel_auth
        channel = params[:channel_name].to_s
        socket_id = params[:socket_id].to_s
        result = LocalChat.authorize(chat, channel)
        raise LocalChat::Error.new("forbidden", "You can't subscribe to this channel.") unless result

        if channel.start_with?("presence-")
          render json: Hibira.client.authenticate(channel, socket_id, result)
        else
          render json: Hibira.client.authenticate(channel, socket_id)
        end
      rescue ::Pusher::Error
        raise LocalChat::Error.new("invalid", "Invalid socket_id or channel.", status: 400)
      end

      def index
        rows, cursor = chat.list_conversations(cursor: params[:cursor], limit: int(:limit) || 50,
                                               archived: %w[1 true yes].include?(params[:archived].to_s))
        render json: { conversations: Serializer.conversations(chat, rows), next_cursor: cursor }
      end

      def create
        conv, created = chat.create_conversation(body)
        render json: { conversation: Serializer.conversation(chat, chat.get_conversation(conv.id)) },
               status: created ? :created : :ok
      end

      def show
        render json: { conversation: Serializer.conversation(chat, chat.get_conversation(params[:conversation])) }
      end

      def update
        render json: { conversation: Serializer.conversation(chat, chat.update_conversation(params[:conversation], body)) }
      end

      def members
        rows = chat.list_members(params[:conversation])
        names = chat.users(rows.map(&:user_id))
        render json: { members: rows.map { |m| Serializer.member(m, names) } }
      end

      def add_member
        row = chat.add_member(params[:conversation], body)
        render json: { member: Serializer.member(row, chat.users([row.user_id])) }, status: :created
      end

      def remove_member
        chat.remove_member(params[:conversation], params[:user])
        head :no_content
      end

      def messages
        result = chat.messages(params[:conversation], after: int(:after), since_rev: int(:since_rev),
                                                      before: int(:before), limit: int(:limit) || 50)
        result[:messages] = Serializer.messages(chat, result[:messages])
        result[:changes] = Serializer.messages(chat, result[:changes]) if result.key?(:changes)
        render json: result
      end

      def send_message
        msg, created = chat.send_message(params[:conversation], body)
        render json: { message: Serializer.message(chat, msg) }, status: created ? :created : :ok
      end

      def edit_message
        render json: { message: Serializer.message(chat, chat.edit(params[:conversation], int(:seq), body)) }
      end

      def delete_message
        render json: { message: Serializer.message(chat, chat.delete(params[:conversation], int(:seq))) }
      end

      def react
        msg = chat.react(params[:conversation], int(:seq), body["emoji"], add: true)
        render json: { message: Serializer.message(chat, msg) }
      end

      def unreact
        msg = chat.react(params[:conversation], int(:seq), request.query_parameters["emoji"], add: false)
        render json: { message: Serializer.message(chat, msg) }
      end

      def read
        last_read, unread = chat.read(params[:conversation], body["seq"])
        render json: { last_read_seq: last_read, unread: unread }
      end

      def typing
        chat.typing(params[:conversation], step: body["step"],
                                           socket_id: request.headers["X-Hibira-Socket-Id"] || body["socket_id"])
        head :no_content
      end

      def search
        rows = chat.search(params[:conversation], request.query_parameters["q"], limit: int(:limit) || 50)
        render json: { messages: Serializer.messages(chat, rows) }
      end

      def upload
        att = chat.upload(params[:conversation], params[:file])
        render json: { attachment: Serializer.attachment(att) }, status: :created
      end

      def download
        att = chat.attachment(params[:attachment])
        raise LocalChat.not_found("Attachment") unless att.respond_to?(:file) && att.file.attached?

        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
        send_data att.file.download, filename: att.name, type: att.mime,
                                     disposition: att.mime.start_with?("image/") ? "inline" : "attachment"
      end

      private

      SEND_ACTIONS = %w[create update add_member remove_member send_message edit_message delete_message react unreact
                        upload].freeze

      def hibira_chat_wrap
        response.headers["X-Hibira-Chat-Spec"] = LocalChat::SPEC
        response.headers["Cache-Control"] = "no-store"
        chat
        limit!(SEND_ACTIONS.include?(action_name) ? :send : :read)
        yield
      rescue LocalChat::Error => e
        e.headers.each { |k, v| response.headers[k] = v }
        render json: e.body, status: e.status
      rescue ActionDispatch::Http::Parameters::ParseError, JSON::ParserError
        render json: { error: { code: "invalid", message: "The body is not valid JSON." } }, status: :bad_request
      end

      def chat
        @chat ||= begin
          cfg = LocalChat.config
          user = hibira_chat_token_user || cfg.current_user.call(self)
          raise LocalChat::Error.new("unauthenticated", "Sign in to use the chat.") if user.nil?

          identity = cfg.identity.call(user).transform_keys(&:to_sym)
          tenant = cfg.tenant&.call(self)
          LocalChat::Chat.new(user_id: identity[:id], tenant_id: tenant, controller: self, identity: identity)
        end
      end

      def hibira_chat_token_user
        return @hibira_chat_token_user if defined?(@hibira_chat_token_user)

        @hibira_chat_token_user = LocalChat.config.authenticate&.call(self)
      end

      def hibira_chat_token_user? = !hibira_chat_token_user.nil?

      def limit!(kind)
        per_minute = kind == :send ? LocalChat.config.sends_per_minute : LocalChat.config.reads_per_minute
        return unless per_minute

        window = Time.now.to_i / 60
        key = "hibira-chat:#{kind}:#{chat.tenant_id}:#{chat.user_id}:#{window}"
        count = Rails.cache.increment(key, 1, expires_in: 70.seconds)
        if count.nil?
          Rails.cache.write(key, 1, expires_in: 70.seconds, raw: true)
          count = 1
        end
        return if count <= per_minute

        retry_after = (60 - (Time.now.to_i % 60)).to_s
        raise LocalChat::Error.new("rate_limited", "Too many requests. Try again shortly.",
                                   headers: { "Retry-After" => retry_after })
      end

      def body
        @body ||= begin
          raw = request.raw_post.to_s
          data = raw.empty? ? {} : JSON.parse(raw)
          raise LocalChat::Error.new("invalid", "The body must be a JSON object.", status: 400) unless data.is_a?(Hash)

          data
        end
      end

      def int(name)
        value = params[name]
        return nil if value.nil? || value.to_s.empty?
        unless value.to_s.match?(/\A\d+\z/)
          raise LocalChat::Error.new("invalid", "#{name} must be a whole number.", details: { name => ["Not a number."] },
                                                                                    status: 400)
        end

        value.to_i
      end
    end
  end
end
