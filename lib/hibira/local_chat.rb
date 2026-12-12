# frozen_string_literal: true

require "hibira/local_chat/config"

module Hibira
  # Customer-managed chat: conversations, members and messages in your own
  # database through Active Record, with Hibira carrying only change hints
  # (seq, rev, user IDs) on private channels. Implements the shared
  # customer-managed chat spec v1.1 (hibira-io/chat-ui spec/).
  #
  #   bin/rails generate hibira:chat && bin/rails db:migrate
  #   # config/initializers/hibira.rb: config.local_chat.enabled = true
  #   bin/rails hibira:chat:outbox        # the worker that publishes hints
  module LocalChat
    SPEC = "1.1"
    MANAGERS = %w[owner admin].freeze

    STATUS = {
      "invalid" => 422, "unauthenticated" => 401, "forbidden" => 403, "not_found" => 404,
      "conflict" => 409, "too_large" => 413, "rate_limited" => 429, "error" => 500
    }.freeze

    # An error in the spec's shape: { error: { code, message, details? } }.
    class Error < Hibira::Error
      attr_reader :code, :details, :status, :headers

      def initialize(code, message, details: nil, status: nil, headers: {})
        super(message)
        @code = code
        @details = details
        @status = status || STATUS.fetch(code, 400)
        @headers = headers
      end

      def body
        error = { code: code, message: message }
        error[:details] = details if details
        { error: error }
      end
    end

    module_function

    def config = Hibira.config.local_chat
    def table(name) = "#{config.table_prefix}#{name}"
    def conversation_channel(id) = "private-chat.#{id}"
    def user_channel(id) = "private-chat-user.#{id}"

    def not_found(what = "Conversation") = Error.new("not_found", "#{what} not found.")
    def forbidden(message = "You can't do that in this conversation.") = Error.new("forbidden", message)
    def invalid(field, message) = Error.new("invalid", message, details: { field => [message] })

    CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

    # A 26-character, time-ordered, globally unique ID.
    def ulid
      value = (Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) << 80) | SecureRandom.random_number(1 << 80)
      Array.new(26) { |i| CROCKFORD[(value >> (5 * (25 - i))) & 31] }.join
    end

    def iso(time) = time&.utc&.iso8601(6)

    # Channel auth for chat channels: private-chat.{id} and presence-chat.{id}
    # for current members, private-chat-user.{id} for that user only.
    def chat_channel?(channel)
      config.enabled? && channel.to_s.start_with?("private-chat.", "presence-chat.", "private-chat-user.")
    end

    def authorize(chat, channel)
      if channel.start_with?("private-chat-user.")
        return channel == user_channel(chat.user_id)
      end

      prefix = channel.start_with?("presence-chat.") ? "presence-chat." : "private-chat."
      id = channel.delete_prefix(prefix)
      return false if id.empty?

      member = chat.membership(id)
      chat.allow!("view", member.conversation)
      return true if prefix == "private-chat."

      { user_id: chat.user_id, user_info: { name: chat.identity[:name] || chat.user_id } }
    rescue Error
      false
    end
  end
end

require "hibira/local_chat/outbox"
require "hibira/local_chat/service"
require "hibira/local_chat/serializer"
