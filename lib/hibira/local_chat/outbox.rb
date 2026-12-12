# frozen_string_literal: true

module Hibira
  module LocalChat
    # The transactional outbox. Each change writes its hint rows in the same
    # transaction (enqueue). After the commit they are published through
    # Active Job (publish: :after_commit), and `bin/rails hibira:chat:outbox`
    # publishes what is left: rows whose first try failed, or every row with
    # publish: :worker.
    #
    # Rows are claimed with a lease (a conditional UPDATE on claimed_until),
    # so two workers never publish the same row at once and a crashed
    # worker's rows come back when the lease runs out. Failures back off
    # exponentially with jitter; after outbox_max_attempts a row is dead
    # (kept with dead_at and the error class) until retry_dead. Delivery is
    # at least once: hints are idempotent.
    module Outbox
      # Pseudo event: close the Hibira connections of user channel[5..].
      TERMINATE = "hibira:terminate"

      module_function

      def model = Hibira::LocalChat::OutboxEvent

      def enqueue(channel, event, payload)
        now = Time.current
        row = model.create!(channel: channel, event: event, payload: payload, attempts: 0, available_at: now, created_at: now)
        defer(row.id) if LocalChat.config.publish.to_s == "after_commit"
        row
      end

      # Collects the rows written in one transaction and publishes them in one
      # job once it commits (nothing for a rollback).
      def defer(id)
        tx = model.respond_to?(:current_transaction) ? model.current_transaction : nil
        if tx.respond_to?(:after_rollback) # Rails 7.2+: public transaction callbacks
          return publish_later([id]) unless tx.open?

          batch = pending(tx)
          batch << id
          return unless batch.size == 1

          tx.after_commit { publish_later(release(tx)) }
          tx.after_rollback { release(tx) }
        else
          connection = model.connection
          return publish_later([id]) unless connection.transaction_open?

          tx = connection.current_transaction
          batch = pending(tx)
          batch << id
          connection.add_transaction_record(Callback.new(-> { publish_later(release(tx)) }, -> { release(tx) })) if batch.size == 1
        end
      end

      def pending(tx) = ((Thread.current[:hibira_chat_outbox] ||= {}.compare_by_identity)[tx] ||= [])

      def release(tx) = (Thread.current[:hibira_chat_outbox] || {}).delete(tx) || []

      # Transaction callbacks for Rails < 7.2.
      class Callback
        def initialize(on_commit, on_rollback)
          @on_commit = on_commit
          @on_rollback = on_rollback
        end

        def has_transactional_callbacks? = true # rubocop:disable Naming/PredicatePrefix
        def trigger_transactional_callbacks? = true
        def before_committed!; end

        def committed!(should_run_callbacks: true)
          @on_commit.call if should_run_callbacks
        end

        def rolledback!(*, **) = @on_rollback.call
      end

      def publish_later(ids)
        return if ids.empty? || !Hibira.config.configured?

        Hibira::LocalChat::PublishJob.set(queue: LocalChat.config.queue).perform_later(ids)
      rescue StandardError => e
        Rails.logger&.warn("hibira chat: could not enqueue publishing (#{e.class}: #{e.message}); the worker will retry")
        warn e.full_message if ENV["HIBIRA_DEBUG"]
      end

      def due(now = Time.current)
        model.where(published_at: nil, dead_at: nil).where(available_at: ..now)
             .where("claimed_until IS NULL OR claimed_until < ?", now)
      end

      def claim(limit: 100, ids: nil)
        now = Time.current
        scope = due(now)
        scope = scope.where(id: ids) if ids
        lease = now + LocalChat.config.outbox_lease_seconds
        claimed = scope.order(:id).limit(limit).pluck(:id).select do |id|
          due(now).where(id: id).update_all(claimed_until: lease) == 1
        end
        model.where(id: claimed).order(:id).to_a.each { |row| row.instance_variable_set(:@lease, lease) }
      end

      def backoff(attempts)
        c = LocalChat.config
        [c.outbox_backoff_cap, c.outbox_backoff_base * (2**[attempts - 1, 0].max)].min * rand(0.8..1.2)
      end

      def done(row)
        model.where(id: row.id, claimed_until: row.instance_variable_get(:@lease))
             .update_all(published_at: Time.current, claimed_until: nil, last_error: nil)
      end

      def failed(row, error)
        attempts = row.attempts + 1
        now = Time.current
        status = error.message.to_s[/status code (\d{3})/, 1]
        label = "#{error.class.name}#{status ? " (HTTP #{status})" : ''}"[0, 500]
        fields = { attempts: attempts, claimed_until: nil, last_error: label }
        if attempts >= LocalChat.config.outbox_max_attempts
          fields[:dead_at] = now
        else
          fields[:available_at] = now + backoff(attempts)
        end
        model.where(id: row.id, claimed_until: row.instance_variable_get(:@lease)).update_all(fields)
        Rails.logger&.warn("hibira chat: hint #{row.id} failed (#{label}), attempt #{attempts}")
      end

      # Claims and publishes due rows. Returns [published, failed].
      def publish(limit: 100, ids: nil, client: Hibira.client)
        rows = claim(limit: limit, ids: ids)
        ok = bad = 0
        terminations, events = rows.partition { |r| r.event == TERMINATE }
        terminations.each do |row|
          client.post("/users/#{row.channel.delete_prefix('user:')}/terminate_connections", {})
          done(row)
          ok += 1
        rescue StandardError => e
          failed(row, e)
          bad += 1
        end
        events.each_slice(10) do |chunk|
          if chunk.size == 1
            client.trigger(chunk[0].channel, chunk[0].event, chunk[0].payload)
          else
            client.trigger_batch(chunk.map { |r| { channel: r.channel, name: r.event, data: r.payload } })
          end
          chunk.each { |row| done(row) }
          ok += chunk.size
        rescue StandardError => e
          chunk.each { |row| failed(row, e) }
          bad += chunk.size
        end
        [ok, bad]
      end

      def status
        now = Time.current
        pending = model.where(published_at: nil, dead_at: nil)
        oldest = pending.minimum(:created_at)
        {
          pending: pending.count, due: due(now).count, dead: model.where.not(dead_at: nil).count,
          published: model.where.not(published_at: nil).count,
          oldest_pending_seconds: oldest && (now - oldest).to_i
        }
      end

      def retry_dead
        model.where.not(dead_at: nil).where(published_at: nil)
             .update_all(dead_at: nil, attempts: 0, available_at: Time.current, claimed_until: nil)
      end

      def prune(hours: LocalChat.config.outbox_keep_hours)
        model.where(published_at: ...(Time.current - (hours * 3600))).delete_all
      end
    end
  end
end
