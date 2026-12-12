# frozen_string_literal: true

namespace :hibira do
  desc "Check the Hibira settings and credentials"
  task check: :environment do
    ok, lines = Hibira::Check.run
    puts lines
    exit 1 unless ok
  end
end

namespace :hibira do
  namespace :chat do
    desc "Publish customer-managed chat hints from the outbox (ONCE=1 for one pass, BATCH=100, SLEEP=1)"
    task outbox: :environment do
      abort "Hibira is not configured: set #{Hibira.config.missing.join(', ')}" unless Hibira.config.configured?

      stop = false
      %w[INT TERM].each { |sig| trap(sig) { stop = true } }
      batch = Integer(ENV.fetch("BATCH", 100))
      pause = Float(ENV.fetch("SLEEP", 1))
      loop do
        ok, failed = Hibira::LocalChat::Outbox.publish(limit: batch)
        puts "published #{ok}, failed #{failed}" if ok.positive? || failed.positive?
        break if ENV["ONCE"] || stop

        sleep pause if ok.zero? && failed.zero?
      end
    end

    namespace :outbox do
      desc "Counts of pending, due and dead chat hints (JSON)"
      task status: :environment do
        puts Hibira::LocalChat::Outbox.status.to_json
      end

      desc "Queue dead chat hints again"
      task retry_dead: :environment do
        puts "#{Hibira::LocalChat::Outbox.retry_dead} dead row(s) queued again."
      end
    end

    desc "Delete published outbox rows and unattached uploads (MESSAGES_OLDER_THAN_DAYS=n also deletes old messages)"
    task prune: :environment do
      puts "outbox: #{Hibira::LocalChat::Outbox.prune} published row(s) deleted"
      stale = Hibira::LocalChat::Attachment.where(message_id: nil).where(created_at: ...24.hours.ago)
      n = 0
      stale.find_each do |att|
        att.file.purge_later if att.respond_to?(:file) && att.file.attached?
        att.delete
        n += 1
      end
      puts "uploads: #{n} unattached file(s) deleted"
      if (days = ENV["MESSAGES_OLDER_THAN_DAYS"].presence)
        old = Hibira::LocalChat::Message.where(created_at: ...Integer(days).days.ago)
        puts "messages: #{old.destroy_all.size} row(s) deleted (older than #{days} days)"
      end
    end
  end
end
