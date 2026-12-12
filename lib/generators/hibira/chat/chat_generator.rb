# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module Hibira
  module Generators
    # bin/rails generate hibira:chat
    #
    # Creates the migration for customer-managed chat (tables per the shared
    # spec/schema.md) and turns the chat on in config/initializers/hibira.rb.
    class ChatGenerator < ::Rails::Generators::Base
      include ::ActiveRecord::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      desc "Adds customer-managed chat: a migration for the chat tables and config.local_chat.enabled = true."

      class_option :prefix, type: :string, default: nil, desc: 'Table prefix (default: config.local_chat.table_prefix, "chat_")'

      def create_migration_file
        migration_template "create_hibira_chat.rb.tt", File.join(db_migrate_path, "create_hibira_chat.rb")
      end

      def enable_in_initializer
        path = "config/initializers/hibira.rb"
        line = "  config.local_chat.enabled = true\n"
        if File.exist?(File.join(destination_root, path)) && File.read(File.join(destination_root, path)).include?("Hibira.configure do |config|")
          inject_into_file path, line, after: "Hibira.configure do |config|\n"
        else
          create_file path, "# frozen_string_literal: true\n\nHibira.configure do |config|\n#{line}end\n"
        end
      end

      def show_next_steps
        say <<~TEXT

          Customer-managed chat is on. Next:

            bin/rails db:migrate
            bin/rails hibira:chat:outbox      # the worker that publishes hints (keep it running)

          Routes are at /#{Hibira.config.local_chat.route_prefix} (spec/openapi.yaml); channel auth is
          POST /#{Hibira.config.route_prefix}/auth for session users or /#{Hibira.config.local_chat.route_prefix}/auth.
          Attachments use Active Storage (bin/rails active_storage:install).
        TEXT
      end

      private

      def table_prefix = options[:prefix] || Hibira.config.local_chat.table_prefix
      def migration_version = "[#{::ActiveRecord::VERSION::MAJOR}.#{::ActiveRecord::VERSION::MINOR}]"
    end
  end
end
