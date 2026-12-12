# frozen_string_literal: true

require "rails/engine"
# Turbo::StreamsChannel subclasses ActionCable::Channel::Base, so the
# constants must load even in apps generated with --skip-action-cable. No
# Action Cable server is mounted or needed.
require "action_cable"

module Hibira
  class Engine < ::Rails::Engine
    initializer "hibira.assets" do |app|
      if app.config.respond_to?(:assets)
        app.config.assets.paths << root.join("app/javascript")
        app.config.assets.precompile += %w[hibira/turbo.js] if app.config.assets.respond_to?(:precompile)
      end
    end

    initializer "hibira.importmap", before: "importmap" do |app|
      if app.config.respond_to?(:importmap)
        app.config.importmap.paths << root.join("config/importmap.rb")
        app.config.importmap.cache_sweepers << root.join("app/javascript")
      end
    end

    # The chat models and job need Active Record and Active Job. Apps that
    # don't load them never autoload or eager load those files.
    initializer "hibira.local_chat.autoload", before: :set_autoload_paths do
      autoloaders = ::Rails.autoloaders
      autoloaders.main.ignore(root.join("app/models/hibira/local_chat")) unless defined?(::ActiveRecord::Railtie)
      autoloaders.main.ignore(root.join("app/jobs/hibira/local_chat")) unless defined?(::ActiveJob::Railtie)
    end

    initializer "hibira.helpers" do
      ActiveSupport.on_load(:action_view) do
        include Hibira::StreamsHelper
        include Hibira::LiveChatHelper
      end
      ActiveSupport.on_load(:action_controller_base) do
        include Hibira::WaitingRoom::Controller
      end
      ActiveSupport.on_load(:action_controller_api) do
        include Hibira::WaitingRoom::Controller
      end
    end

    # The Hibira routes are drawn straight into the app's routes (like Active
    # Storage's), under Hibira.config.route_prefix.
    initializer "hibira.routes" do |app|
      app.routes.prepend do
        next unless Hibira.config.draw_routes

        scope Hibira.config.route_prefix, module: "hibira", as: "hibira" do
          post "turbo/auth" => "turbo_auth#create", as: :turbo_auth
          post "auth" => "channel_auth#create", as: :channel_auth
          post "webhooks" => "webhooks#create", as: :webhooks
          get "push/token" => "push_tokens#show", as: :push_token
        end
      end

      app.routes.prepend do
        chat = Hibira.config.local_chat
        next unless chat.enabled?

        scope chat.route_prefix, module: "hibira/local_chat", as: "hibira_chat", defaults: { format: :json } do
          get "me" => "chat#me"
          post "auth" => "chat#channel_auth"
          get "conversations" => "chat#index"
          post "conversations" => "chat#create"
          get "conversations/:conversation" => "chat#show"
          patch "conversations/:conversation" => "chat#update"
          get "conversations/:conversation/members" => "chat#members"
          post "conversations/:conversation/members" => "chat#add_member"
          delete "conversations/:conversation/members/:user" => "chat#remove_member", constraints: { user: %r{[^/]+} }
          get "conversations/:conversation/messages" => "chat#messages"
          post "conversations/:conversation/messages" => "chat#send_message"
          patch "conversations/:conversation/messages/:seq" => "chat#edit_message"
          delete "conversations/:conversation/messages/:seq" => "chat#delete_message"
          post "conversations/:conversation/messages/:seq/reactions" => "chat#react"
          delete "conversations/:conversation/messages/:seq/reactions" => "chat#unreact"
          post "conversations/:conversation/read" => "chat#read"
          post "conversations/:conversation/typing" => "chat#typing"
          get "conversations/:conversation/search" => "chat#search"
          post "conversations/:conversation/attachments" => "chat#upload"
          get "attachments/:attachment" => "chat#download", as: :attachment
        end
      end
    end

    config.to_prepare do
      if defined?(::Turbo::StreamsChannel)
        singleton = ::Turbo::StreamsChannel.singleton_class
        singleton.prepend(Hibira::Turbo::Broadcasts) unless singleton < Hibira::Turbo::Broadcasts
      end
      if defined?(::Turbo::StreamsHelper) && !(::Turbo::StreamsHelper < Hibira::TurboStreamFrom)
        ::Turbo::StreamsHelper.prepend(Hibira::TurboStreamFrom)
      end
    end
  end
end
