# frozen_string_literal: true

module Hibira
  module LocalChat
    class Member < Record
      self.table_name = LocalChat.table("conversation_members")

      belongs_to :conversation, class_name: "Hibira::LocalChat::Conversation"
      scope :current, -> { where(left_at: nil) }
    end
  end
end
