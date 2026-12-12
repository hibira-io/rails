# frozen_string_literal: true

module Hibira
  module LocalChat
    class Mention < Record
      self.table_name = LocalChat.table("mentions")
    end
  end
end
