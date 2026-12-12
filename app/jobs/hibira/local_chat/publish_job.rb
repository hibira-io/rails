# frozen_string_literal: true

module Hibira
  module LocalChat
    # Publishes outbox rows right after their transaction commits. Failures
    # stay in the outbox for `bin/rails hibira:chat:outbox` to retry.
    class PublishJob < ::ActiveJob::Base
      queue_as { Hibira::LocalChat.config.queue }

      def perform(ids)
        Hibira::LocalChat::Outbox.publish(ids: ids)
      end
    end
  end
end
