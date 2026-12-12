# frozen_string_literal: true

module Hibira
  module LocalChat
    # A report about a message or a conversation, for your moderators.
    class Moderation < Record
      self.table_name = LocalChat.table("moderations")
    end
  end
end
