# frozen_string_literal: true

module Hibira
  module LocalChat
    # Base of the chat tables. Uses your app's primary database connection.
    class Record < ::ActiveRecord::Base
      self.abstract_class = true
    end
  end
end
