# frozen_string_literal: true

module Hibira
  module LocalChat
    # Settings for customer-managed chat, in config/initializers/hibira.rb:
    #
    #   Hibira.configure do |config|
    #     config.local_chat.enabled = true
    #     config.local_chat.tenant = ->(controller) { controller.current_account&.id }
    #   end
    class Config
      # Draws the chat routes and turns on channel auth for chat channels.
      attr_accessor :enabled
      # Routes prefix, default "api/chat".
      attr_accessor :route_prefix
      # Table prefix, default "chat_". Read by the models and the generated
      # migration: set it before generating the migration and leave it.
      attr_accessor :table_prefix
      # ->(controller) { user or nil }, tried before current_user. Use it for
      # bearer tokens (no CSRF check for these).
      attr_accessor :authenticate
      # ->(controller) { user or nil }: the session user. Writes made this
      # way need a valid CSRF token, as in the rest of your app. Defaults to
      # current_user or Current.user.
      attr_accessor :current_user
      # ->(user) { { id:, name:, avatar_url: } }. Defaults to user.id,
      # user.name (or first + last name, or email) and user.avatar_url.
      attr_accessor :identity
      # ->(ids, controller) { { "id" => { id:, name:, avatar_url: } } } for
      # the IDs that are users the requester may chat with. Defaults to
      # user_class.where(id: ids).
      attr_accessor :users
      # The user model for the default users lookup, default "User".
      attr_accessor :user_class
      # ->(controller) { tenant ID or nil }: every query is scoped by it.
      attr_accessor :tenant
      # ->(controller, action, conversation, message) { true / false }.
      attr_accessor :policy
      # :after_commit (publish right after the commit through Active Job,
      # the worker retries what failed) or :worker (only the worker).
      attr_accessor :publish
      # The Active Job queue for publishing hints.
      attr_accessor :queue
      attr_accessor :outbox_lease_seconds, :outbox_max_attempts, :outbox_backoff_base, :outbox_backoff_cap,
                    :outbox_keep_hours
      # Closes a removed member's Hibira connections (apps using
      # pusher:signin with the same user IDs).
      attr_accessor :terminate_removed
      attr_accessor :max_text, :max_metadata_bytes, :max_members, :max_upload_bytes, :allowed_upload_types
      # Per user per minute; nil turns a limit off. Uses Rails.cache.
      attr_accessor :sends_per_minute, :reads_per_minute

      def initialize
        @enabled = false
        @route_prefix = "api/chat"
        @table_prefix = "chat_"
        @current_user = lambda do |controller|
          if controller.respond_to?(:current_user, true)
            controller.send(:current_user)
          elsif defined?(::Current) && ::Current.respond_to?(:user)
            ::Current.user
          end
        end
        @identity = lambda do |user|
          name = user.try(:name).presence ||
                 [user.try(:first_name), user.try(:last_name)].compact_blank.join(" ").presence ||
                 user.try(:email_address).presence || user.try(:email).presence || user.id.to_s
          { id: user.id.to_s, name: name, avatar_url: user.try(:avatar_url) }
        end
        @user_class = "User"
        @users = lambda do |ids, _controller|
          klass = Hibira.config.local_chat.user_class.constantize
          scope = klass.where(klass.primary_key => ids)
          scope.each_with_object({}) do |user, found|
            item = Hibira.config.local_chat.identity.call(user)
            found[item[:id].to_s] = item
          end
        end
        @publish = :after_commit
        @queue = :default
        @outbox_lease_seconds = 30
        @outbox_max_attempts = 12
        @outbox_backoff_base = 1.0
        @outbox_backoff_cap = 300.0
        @outbox_keep_hours = 24
        @terminate_removed = false
        @max_text = 4000
        @max_metadata_bytes = 8192
        @max_members = 500
        @max_upload_bytes = 10 * 1024 * 1024
        @allowed_upload_types = nil
        @sends_per_minute = 30
        @reads_per_minute = 120
      end

      def enabled? = !!enabled
    end
  end
end
