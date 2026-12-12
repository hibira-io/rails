# frozen_string_literal: true

# ruby test/conformance/setup.rb: creates the tables and the people, prints
# the CHAT_TOKEN_* lines.
require_relative "app"
require_relative "../support/chat_schema"

conn = ActiveRecord::Base.connection
ChatSchema.load! unless conn.table_exists?("chat_conversations")
%w[alice bob carol tina].each { |name| Person.find_or_create_by!(name: name) { |p| p.tenant = TENANTS[name] } }
%w[A B C T].zip(%w[alice bob carol tina]).each { |letter, name| puts "CHAT_TOKEN_#{letter}=test-#{name}" }
