# frozen_string_literal: true

module Hibira
  # Signs subscriptions to your own private- and presence- channels through
  # Hibira.config.authorize_channel. Inherits from your ApplicationController
  # (Hibira.config.parent_controller), so current_user, the session and CSRF
  # protection work as in the rest of your app.
  class ChannelAuthController < Hibira.config.parent_controller.constantize
    def create
      channel_name = params[:channel_name].to_s
      socket_id = params[:socket_id].to_s
      return chat_channel(channel_name, socket_id) if Hibira::LocalChat.chat_channel?(channel_name)

      authorize = Hibira.config.authorize_channel

      return head(:forbidden) if authorize.nil? || Hibira::Turbo.turbo_channel?(channel_name)
      return head(:forbidden) unless channel_name.start_with?("private-", "presence-")

      result = authorize.call(channel_name, self)
      return head(:forbidden) unless result

      if channel_name.start_with?("presence-")
        return head(:forbidden) unless result.is_a?(Hash) && result.with_indifferent_access[:user_id].present?

        render json: Hibira.client.authenticate(channel_name, socket_id, presence_data(result))
      else
        render json: Hibira.client.authenticate(channel_name, socket_id)
      end
    rescue ::Pusher::Error
      head :unprocessable_entity
    end

    private

    # private-chat.*, presence-chat.* and private-chat-user.* when
    # customer-managed chat is on (Hibira::LocalChat.authorize).
    def chat_channel(channel_name, socket_id)
      cfg = Hibira::LocalChat.config
      user = cfg.authenticate&.call(self) || cfg.current_user.call(self)
      return head(:forbidden) if user.nil?

      identity = cfg.identity.call(user).transform_keys(&:to_sym)
      chat = Hibira::LocalChat::Chat.new(user_id: identity[:id], tenant_id: cfg.tenant&.call(self), controller: self,
                                         identity: identity)
      result = Hibira::LocalChat.authorize(chat, channel_name)
      return head(:forbidden) unless result

      if channel_name.start_with?("presence-")
        render json: Hibira.client.authenticate(channel_name, socket_id, result)
      else
        render json: Hibira.client.authenticate(channel_name, socket_id)
      end
    end

    def presence_data(result)
      result = result.with_indifferent_access
      { user_id: result[:user_id].to_s, user_info: result[:user_info] || {} }
    end
  end
end
