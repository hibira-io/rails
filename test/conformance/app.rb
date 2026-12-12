# frozen_string_literal: true

# A minimal Rails app for the cross-framework conformance suite
# (hibira-io/chat-ui spec/conformance). DATABASE_URL picks the database:
#   sqlite3:/tmp/chat.sqlite3   postgres://postgres:postgres@127.0.0.1/chat   trilogy://root:root@127.0.0.1/chat
# Bearer tokens are "test-<name>" for the seeded people (test only).
ENV["RAILS_ENV"] ||= "production"
ENV["HIBIRA_APP_ID"] ||= "1"
ENV["HIBIRA_APP_KEY"] ||= "conformance-key"
ENV["HIBIRA_APP_SECRET"] ||= "conformance-secret"
ENV["DATABASE_URL"] ||= "sqlite3:/tmp/hibira-chat-rails.sqlite3"
ENV["SECRET_KEY_BASE"] ||= "c" * 64

require "rails"
require "action_controller/railtie"
require "action_view/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "active_storage/engine"
require "action_cable/engine"
require "turbo-rails"
require "hibira-rails"

class ConformanceApp < Rails::Application
  config.root = __dir__
  config.eager_load = true
  config.hosts.clear
  config.logger = Logger.new($stdout, level: Logger::WARN)
  config.active_job.queue_adapter = :inline
  config.active_storage.service = :local
  config.cache_store = :memory_store
  config.secret_key_base = ENV["SECRET_KEY_BASE"]
  config.action_controller.allow_forgery_protection = true
  config.require_master_key = false
  config.active_record.dump_schema_after_migration = false
end

class ApplicationController < ActionController::Base
  protect_from_forgery with: :exception
end

class Person < ActiveRecord::Base; end

TENANTS = { "tina" => "t2" }.freeze

Hibira.configure do |config|
  config.local_chat.enabled = true
  config.local_chat.user_class = "Person"
  config.local_chat.authenticate = lambda do |controller|
    token = controller.request.authorization.to_s[/\ABearer test-(\w+)\z/, 1]
    token && Person.find_by(name: token)
  end
  config.local_chat.tenant = ->(controller) { TENANTS[controller.request.authorization.to_s[/\ABearer test-(\w+)\z/, 1]] }
  # Conformance: nothing reaches Hibira, hints stay in the outbox. The live
  # end-to-end check sets CHAT_PUBLISH=after_commit and points HIBIRA_* at a
  # local pusher-server.
  config.local_chat.publish = (ENV["CHAT_PUBLISH"] || "worker").to_sym
end

Rails.application.initialize!
