# frozen_string_literal: true

module IdempotencyGuard
  module Stores
    # Adapter for any cache object with this interface (Rails.cache, a Redis or
    # Memcached backed ActiveSupport::Cache store, or your own):
    #
    #   read(key)
    #   write(key, value, expires_in: seconds, unless_exist: true/false)  # truthy on success
    #   delete(key)
    #
    # The lock is taken with `unless_exist: true`, which Redis and Memcached backed
    # stores execute atomically, so it is safe to share across processes and servers.
    class CacheStore
      def initialize(cache, namespace: "idempotency_guard")
        %i[read write delete].each do |name|
          raise ArgumentError, "cache must respond to ##{name}" unless cache.respond_to?(name)
        end

        @cache = cache
        @namespace = namespace
      end

      def claim(key, fingerprint, lock_ttl)
        name = namespaced(key)
        lock = { "state" => "processing", "fingerprint" => fingerprint }

        2.times do
          return [:acquired, nil] if @cache.write(name, lock, expires_in: lock_ttl, unless_exist: true)

          entry = @cache.read(name)
          next if entry.nil? # it expired between the write and the read, try once more

          return interpret(entry, fingerprint)
        end

        [:in_progress, nil]
      end

      def complete(key, fingerprint, response, ttl)
        entry = { "state" => "completed", "fingerprint" => fingerprint, "response" => response }
        @cache.write(namespaced(key), entry, expires_in: ttl)
        nil
      end

      def release(key)
        @cache.delete(namespaced(key))
        nil
      end

      private

      def namespaced(key)
        "#{@namespace}:#{key}"
      end

      def interpret(entry, fingerprint)
        return [:mismatch, nil] if entry["fingerprint"] != fingerprint
        return [:completed, entry["response"]] if entry["state"] == "completed"

        [:in_progress, nil]
      end
    end
  end
end
