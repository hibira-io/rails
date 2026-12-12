# frozen_string_literal: true

module Hibira
  module LocalChat
    # A hint waiting to be published, written in the same transaction as
    # the change it describes. Payloads are hints only, never message text.
    class OutboxEvent < Record
      self.table_name = LocalChat.table("outbox")
      # JSON even where the column reads as text (MariaDB).
      attribute :payload, :json
    end
  end
end
