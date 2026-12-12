# frozen_string_literal: true

module Hibira
  module LocalChat
    class Message < Record
      self.table_name = LocalChat.table("messages")
      attribute :metadata, :json
      attribute :forwarded_from, :json

      belongs_to :conversation, class_name: "Hibira::LocalChat::Conversation"
      has_many :reactions, class_name: "Hibira::LocalChat::Reaction", dependent: :delete_all
      has_many :mentions, class_name: "Hibira::LocalChat::Mention", dependent: :delete_all
      has_many :attachments, class_name: "Hibira::LocalChat::Attachment", dependent: :delete_all

      before_create { self.id ||= LocalChat.ulid }
    end
  end
end
