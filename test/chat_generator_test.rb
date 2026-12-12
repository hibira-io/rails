# frozen_string_literal: true

require "test_helper"
require "rails/generators/test_case"
require "generators/hibira/chat/chat_generator"

class ChatGeneratorTest < Rails::Generators::TestCase
  tests Hibira::Generators::ChatGenerator
  destination File.expand_path("../tmp/chat_generator", __dir__)
  setup :prepare_destination

  test "writes the migration and turns the chat on" do
    FileUtils.mkdir_p(File.join(destination_root, "config/initializers"))
    File.write(File.join(destination_root, "config/initializers/hibira.rb"), "Hibira.configure do |config|\nend\n")

    run_generator

    assert_migration "db/migrate/create_hibira_chat.rb" do |migration|
      assert_match(/create_table :chat_conversations, id: :string, limit: 26/, migration)
      assert_match(/create_table :chat_outbox/, migration)
      assert_match(/utf8mb4_bin/, migration)
    end
    assert_file "config/initializers/hibira.rb", /config.local_chat.enabled = true/
  end

  test "takes a table prefix" do
    run_generator %w[--prefix=app_chat_]
    assert_migration "db/migrate/create_hibira_chat.rb", /create_table :app_chat_messages/
    assert_file "config/initializers/hibira.rb", /config.local_chat.enabled = true/
  end
end
