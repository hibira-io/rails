# frozen_string_literal: true

module Hibira
  module LocalChat
    class Pin < Record
      self.table_name = LocalChat.table("pins")
    end
  end
end
