# frozen_string_literal: true

module Hibira
  module LocalChat
    class Block < Record
      self.table_name = LocalChat.table("blocks")
    end
  end
end
