# frozen_string_literal: true

require "digest"
require "json"
require "stringio"

module IdempotencyGuard
  # Rack middleware that makes unsafe requests (POST, PATCH by default) safe to retry.
  #
  #   use IdempotencyGuard::Middleware, store: IdempotencyGuard::Stores::Memory.new
  #
  # A client sends an `Idempotency-Key` header. The first request with a key runs normally and
  # its response is saved. A retry with the same key gets the saved response back instead of
  # running the endpoint a second time.
  class Middleware
    DEFAULT_METHODS = %w[POST PATCH].freeze
    DEFAULT_EXCLUDED_HEADERS = %w[set-cookie transfer-encoding].freeze
    # Statuses that mean "try again later", so replaying them would be wrong.
    RETRYABLE_STATUSES = [408, 425, 429].freeze
    KEY_FORMAT = /\A[\x21-\x7E]{1,255}\z/.freeze
    DEFAULT_SCOPE = ->(env) { env["HTTP_AUTHORIZATION"] }

    # store              object following the store contract (see Stores::Memory)
    # header             request header that carries the key
    # methods            HTTP methods that are protected
    # ttl                seconds a finished response is kept
    # lock_ttl           seconds an unfinished request holds its key (crash safety net)
    # required           answer 400 when a protected request has no key
    # scope              ->(env) that separates keys between users. Defaults to the
    #                    Authorization header so two clients can never see each other's responses
    # exclude_headers    response headers that are not saved, compared in lowercase
    # max_response_bytes responses bigger than this are delivered but not saved
    # instrument         ->(event, info_hash) called for metrics and logging
    def initialize(app, store: Stores::Memory.new, header: "Idempotency-Key", methods: DEFAULT_METHODS,
                   ttl: 86_400, lock_ttl: 60, required: false, scope: nil,
                   exclude_headers: DEFAULT_EXCLUDED_HEADERS, max_response_bytes: 1_048_576, instrument: nil)
      %i[claim complete release].each do |name|
        raise ArgumentError, "store must respond to ##{name}" unless store.respond_to?(name)
      end
      raise ArgumentError, "ttl must be a positive number" unless ttl.is_a?(Numeric) && ttl.positive?
      raise ArgumentError, "lock_ttl must be a positive number" unless lock_ttl.is_a?(Numeric) && lock_ttl.positive?
      unless max_response_bytes.is_a?(Integer) && max_response_bytes.positive?
        raise ArgumentError, "max_response_bytes must be a positive Integer"
      end

      @app = app
      @store = store
      @env_key = "HTTP_#{header.to_s.upcase.tr('-', '_')}"
      @methods = methods.map { |m| m.to_s.upcase }
      @ttl = ttl
      @lock_ttl = lock_ttl
      @required = required
      @scope = scope || DEFAULT_SCOPE
      @exclude_headers = exclude_headers.map { |h| h.to_s.downcase }
      @max_response_bytes = max_response_bytes
      @instrument = instrument
    end

    def call(env)
      return @app.call(env) unless @methods.include?(env["REQUEST_METHOD"].to_s.upcase)

      key = env[@env_key].to_s.strip
      if key.empty?
        return error(400, "idempotency_key_required", "This request requires an Idempotency-Key header.") if @required

        return @app.call(env)
      end
      unless KEY_FORMAT.match?(key)
        return error(400, "invalid_idempotency_key",
                     "The Idempotency-Key must be 1 to 255 printable ASCII characters without spaces.")
      end

      fingerprint = fingerprint_for(env)
      store_key = store_key_for(env, key)
      state, record = @store.claim(store_key, fingerprint, @lock_ttl)

      case state
      when :acquired
        notify(:acquired, key)
        process(env, key, store_key, fingerprint)
      when :completed
        notify(:replayed, key)
        replay(record)
      when :in_progress
        notify(:in_progress, key)
        error(409, "idempotency_key_in_progress",
              "A request with this Idempotency-Key is still being processed.", "retry-after" => "1")
      when :mismatch
        notify(:mismatch, key)
        error(422, "idempotency_key_reused",
              "This Idempotency-Key was already used with a different request.")
      else
        raise "unknown claim state: #{state.inspect}"
      end
    end

    private

    def process(env, key, store_key, fingerprint)
      begin
        status, headers, body = @app.call(env)
      rescue Exception # rubocop:disable Lint/RescueException
        # Free the key on any failure, otherwise the client would wait for the lock to expire.
        safe_release(store_key)
        notify(:released, key, reason: :error)
        raise
      end

      unless cacheable?(status, headers, body)
        safe_release(store_key)
        notify(:skipped, key, status: status.to_i)
        return [status, headers, body]
      end

      saved_status = status.to_i
      saved_headers = filter_headers(headers)
      recorder = RecordingBody.new(body, @max_response_bytes) do |buffer|
        finish(store_key, fingerprint, key, saved_status, saved_headers, buffer)
      end
      [status, headers, recorder]
    end

    def finish(store_key, fingerprint, key, status, headers, buffer)
      if buffer
        record = { "status" => status, "headers" => headers, "body" => buffer }
        @store.complete(store_key, fingerprint, record, @ttl)
        notify(:stored, key, status: status)
      else
        @store.release(store_key)
        notify(:released, key, reason: :incomplete_or_too_large)
      end
    rescue StandardError => e
      safe_release(store_key)
      notify(:store_error, key, error: e)
    end

    def cacheable?(status, headers, body)
      code = status.to_i
      return false if code >= 500 || RETRYABLE_STATUSES.include?(code)
      return false unless body.respond_to?(:each)
      return false if body.respond_to?(:to_path)
      return false if headers.respond_to?(:key?) && headers.key?("rack.hijack")

      true
    end

    def filter_headers(headers)
      saved = {}
      headers.each_pair do |name, value|
        next if @exclude_headers.include?(name.to_s.downcase)

        saved[name.to_s] = value.is_a?(Array) ? value.map(&:to_s) : value.to_s
      end
      saved
    end

    def replay(record)
      headers = record["headers"].dup
      headers["idempotent-replayed"] = "true"
      [record["status"], headers, [record["body"]]]
    end

    def error(status, code, message, extra_headers = {})
      payload = JSON.generate("error" => { "code" => code, "message" => message })
      headers = { "content-type" => "application/json", "content-length" => payload.bytesize.to_s }
      [status, headers.merge(extra_headers), [payload]]
    end

    def fingerprint_for(env)
      digest = Digest::SHA256.new
      digest << env["REQUEST_METHOD"].to_s.upcase << "\n"
      digest << env["SCRIPT_NAME"].to_s << env["PATH_INFO"].to_s << "\n"
      digest << env["QUERY_STRING"].to_s << "\n"
      digest << read_body(env)
      digest.hexdigest
    end

    # The body is read once for the fingerprint, then handed back to the app as a fresh stream.
    def read_body(env)
      input = env["rack.input"]
      return "" unless input

      input.rewind if input.respond_to?(:rewind)
      body = input.read.to_s
      env["rack.input"] = StringIO.new(body)
      body
    end

    def store_key_for(env, key)
      scope = @scope.call(env).to_s
      scope_id = scope.empty? ? "public" : Digest::SHA256.hexdigest(scope)[0, 32]
      "v1:#{scope_id}:#{key}"
    end

    def safe_release(store_key)
      @store.release(store_key)
    rescue StandardError
      nil
    end

    def notify(event, key, info = {})
      return unless @instrument

      @instrument.call(event, info.merge(key: key))
    rescue StandardError
      nil # metrics must never break a request
    end
  end
end
