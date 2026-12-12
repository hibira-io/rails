# frozen_string_literal: true

# Creates the chat tables (from the generator's migration template), Active
# Storage's tables and a people table in the test database.
require "erb"

module ChatSchema
  module_function

  def migration_source(prefix = "chat_")
    template = File.read(File.expand_path("../../lib/generators/hibira/chat/templates/create_hibira_chat.rb.tt", __dir__))
    context = Object.new
    context.define_singleton_method(:table_prefix) { prefix }
    context.define_singleton_method(:migration_version) do
      "[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
    end
    ERB.new(template, trim_mode: "-").result(context.instance_eval { binding })
  end

  def load!
    ActiveRecord::Migration.verbose = false
    eval(migration_source, TOPLEVEL_BINDING, "create_hibira_chat.rb") # rubocop:disable Security/Eval
    CreateHibiraChat.migrate(:up)
    ActiveRecord::Schema.define do
      create_table :people, force: true do |t|
        t.string :name
        t.string :tenant
      end
    end
    paths = [ActiveStorage::Engine.root.join("db/migrate").to_s]
    if ActiveRecord.gem_version >= Gem::Version.new("7.1")
      ActiveRecord::MigrationContext.new(paths).migrate
    else
      ActiveRecord::MigrationContext.new(paths, ActiveRecord::SchemaMigration).migrate
    end
  end
end

class Person < ActiveRecord::Base; end

ChatSchema.load! if ActiveRecord::Base.connection.adapter_name.match?(/sqlite/i) && !ActiveRecord::Base.connection.table_exists?("chat_conversations")
