# frozen_string_literal: true

module Hibira
  module LocalChat
    class Reaction < Record
      self.table_name = LocalChat.table("reactions")
    end
  end
end
