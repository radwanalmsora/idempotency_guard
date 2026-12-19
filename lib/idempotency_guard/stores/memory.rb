# frozen_string_literal: true

module IdempotencyGuard
  module Stores
    # Thread-safe in-process store. Good for tests, development and single-process apps.
    #
    # Store contract (shared by every store):
    #
    #   claim(key, fingerprint, lock_ttl) -> [state, response]
    #     Atomically looks the key up and, when it is free, locks it.
    #     state is one of:
    #       :acquired    the caller now owns the key and must call complete or release
    #       :in_progress another request owns it right now
    #       :completed   a finished response exists (returned as the second element)
    #       :mismatch    the key exists but was used with a different request
    #
    #   complete(key, fingerprint, response, ttl)  stores the finished response
    #   release(key)                               frees the key without storing anything
    class Memory
      def initialize(max_entries: 10_000, clock: nil)
        raise ArgumentError, "max_entries must be a positive Integer" unless max_entries.is_a?(Integer) && max_entries.positive?

        @max_entries = max_entries
        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @entries = {}
        @mutex = Mutex.new
      end

      def claim(key, fingerprint, lock_ttl)
        @mutex.synchronize do
          now = @clock.call
          entry = @entries[key]
          entry = nil if entry && entry[:expires_at] <= now

          if entry.nil?
            @entries.delete(key)
            @entries[key] = { state: :processing, fingerprint: fingerprint, expires_at: now + lock_ttl }
            evict(now)
            [:acquired, nil]
          elsif entry[:fingerprint] != fingerprint
            [:mismatch, nil]
          elsif entry[:state] == :processing
            [:in_progress, nil]
          else
            [:completed, entry[:response]]
          end
        end
      end

      def complete(key, fingerprint, response, ttl)
        @mutex.synchronize do
          @entries.delete(key)
          @entries[key] = {
            state: :completed,
            fingerprint: fingerprint,
            response: response,
            expires_at: @clock.call + ttl
          }
        end
        nil
      end

      def release(key)
        @mutex.synchronize { @entries.delete(key) }
        nil
      end

      # Number of live entries (expired ones are not counted).
      def size
        @mutex.synchronize do
          now = @clock.call
          @entries.count { |_, entry| entry[:expires_at] > now }
        end
      end

      # Drops expired entries right away.
      def purge
        @mutex.synchronize { purge_expired(@clock.call) }
        nil
      end

      private

      def purge_expired(now)
        @entries.delete_if { |_, entry| entry[:expires_at] <= now }
      end

      def evict(now)
        return if @entries.size <= @max_entries

        purge_expired(now)
        @entries.shift while @entries.size > @max_entries
      end
    end
  end
end
