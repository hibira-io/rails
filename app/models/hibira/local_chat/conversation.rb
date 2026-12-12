# frozen_string_literal: true

module Hibira
  module LocalChat
    class Conversation < Record
      self.table_name = LocalChat.table("conversations")
      self.inheritance_column = nil # "type" is direct or group, not STI
      attribute :metadata, :json

      has_many :members, class_name: "Hibira::LocalChat::Member", dependent: :delete_all
      has_many :messages, class_name: "Hibira::LocalChat::Message", dependent: :destroy
      has_many :attachments, class_name: "Hibira::LocalChat::Attachment", dependent: :delete_all

      before_create { self.id ||= LocalChat.ulid }

      def channel = LocalChat.conversation_channel(id)
    end
  end
end
