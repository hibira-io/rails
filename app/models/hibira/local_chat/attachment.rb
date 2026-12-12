# frozen_string_literal: true

module Hibira
  module LocalChat
    # A file in your Active Storage service. Downloaded only by members,
    # through the chat's authorized route.
    class Attachment < Record
      self.table_name = LocalChat.table("attachments")

      belongs_to :conversation, class_name: "Hibira::LocalChat::Conversation"
      belongs_to :message, class_name: "Hibira::LocalChat::Message", optional: true
      has_one_attached :file if respond_to?(:has_one_attached)

      before_create { self.id ||= LocalChat.ulid }
    end
  end
end
