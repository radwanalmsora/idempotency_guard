# frozen_string_literal: true

require_relative "test_helper"

class TestMiddleware < Minitest::Test
  include RackHelpers

  def build(app, **options)
    IdempotencyGuard::Middleware.new(app, **options)
  end

  def json(body)
    JSON.parse(body)
  end

  # --- pass through -----------------------------------------------------------------

  def test_get_requests_are_not_touched
    app = CountingApp.new(status: 200)
    mw = build(app)
    2.times { consume(mw.call(env_for(method: "GET", key: "abc"))) }
    assert_equal 2, app.calls
  end

  def test_requests_without_a_key_pass_through
    app = CountingApp.new
    mw = build(app)
    2.times { consume(mw.call(env_for)) }
    assert_equal 2, app.calls
  end

  def test_missing_key_is_rejected_when_required
    app = CountingApp.new
    status, headers, body = consume(build(app, required: true).call(env_for))
    assert_equal 400, status
    assert_equal "application/json", headers["content-type"]
    assert_equal "idempotency_key_required", json(body).dig("error", "code")
    assert_equal 0, app.calls
  end

  def test_invalid_keys_are_rejected
    app = CountingApp.new
    mw = build(app)
    ["has space", "a" * 256, "tab\tkey", "émoji"].each do |bad|
      status, _h, body = consume(mw.call(env_for(key: bad)))
      assert_equal 400, status, "expected #{bad.inspect} to be rejected"
      assert_equal "invalid_idempotency_key", json(body).dig("error", "code")
    end
    assert_equal 0, app.calls
  end

  def test_custom_header_name
    app = CountingApp.new
    mw = build(app, header: "X-Request-Id")
    env = env_for
    env["HTTP_X_REQUEST_ID"] = "r-1"
    2.times { consume(mw.call(env.merge("rack.input" => StringIO.new("")))) }
    assert_equal 1, app.calls
  end

  def test_custom_methods
    app = CountingApp.new
    mw = build(app, methods: %w[DELETE])
    2.times { consume(mw.call(env_for(method: "DELETE", key: "k"))) }
    2.times { consume(mw.call(env_for(method: "POST", key: "k"))) }
    assert_equal 3, app.calls # 1 DELETE (replayed once) + 2 unprotected POSTs
  end

  # --- replay -----------------------------------------------------------------------

  def test_retry_gets_the_saved_response_and_app_runs_once
    app = CountingApp.new
    mw = build(app)

    first = consume(mw.call(env_for(key: "pay-1", body: '{"amount":10}')))
    second = consume(mw.call(env_for(key: "pay-1", body: '{"amount":10}')))

    assert_equal 1, app.calls
    assert_equal 201, first[0]
    assert_equal first[0], second[0]
    assert_equal first[2], second[2]
    assert_equal "true", second[1]["idempotent-replayed"]
    assert_nil first[1]["idempotent-replayed"]
    assert_equal "application/json", second[1]["content-type"]
  end

  def test_different_keys_run_separately
    app = CountingApp.new
    mw = build(app)
    consume(mw.call(env_for(key: "a")))
    consume(mw.call(env_for(key: "b")))
    assert_equal 2, app.calls
  end

  def test_app_still_receives_the_request_body
    app = CountingApp.new
    consume(build(app).call(env_for(key: "k", body: "hello body")))
    assert_equal "hello body", app.last_input
  end

  def test_client_errors_are_saved_too
    app = CountingApp.new(status: 422, body: '{"error":"invalid"}')
    mw = build(app)
    2.times { consume(mw.call(env_for(key: "k"))) }
    assert_equal 1, app.calls
  end

  def test_set_cookie_is_not_replayed
    app = CountingApp.new(headers: { "content-type" => "text/plain", "set-cookie" => "sid=1" })
    mw = build(app)
    first = consume(mw.call(env_for(key: "k")))
    replay = consume(mw.call(env_for(key: "k")))
    assert_equal "sid=1", first[1]["set-cookie"]
    assert_nil replay[1]["set-cookie"]
  end

  def test_replay_keeps_original_headers
    app = CountingApp.new(headers: { "content-type" => "text/plain", "location" => "/payments/9" })
    mw = build(app)
    consume(mw.call(env_for(key: "k")))
    replay = consume(mw.call(env_for(key: "k")))
    assert_equal "/payments/9", replay[1]["location"]
  end

  def test_response_is_saved_for_ttl_then_runs_again
    clock = FakeClock.new
    store = IdempotencyGuard::Stores::Memory.new(clock: clock)
    app = CountingApp.new
    mw = build(app, store: store, ttl: 100)
    consume(mw.call(env_for(key: "k")))
    clock.advance(99)
    consume(mw.call(env_for(key: "k")))
    assert_equal 1, app.calls
    clock.advance(2)
    consume(mw.call(env_for(key: "k")))
    assert_equal 2, app.calls
  end

  # --- conflicts --------------------------------------------------------------------

  def test_same_key_with_different_body_is_rejected
    app = CountingApp.new
    mw = build(app)
    consume(mw.call(env_for(key: "k", body: "one")))
    status, _h, body = consume(mw.call(env_for(key: "k", body: "two")))
    assert_equal 422, status
    assert_equal "idempotency_key_reused", json(body).dig("error", "code")
    assert_equal 1, app.calls
  end

  def test_same_key_on_a_different_path_is_rejected
    app = CountingApp.new
    mw = build(app)
    consume(mw.call(env_for(key: "k", path: "/payments")))
    status, = consume(mw.call(env_for(key: "k", path: "/refunds")))
    assert_equal 422, status
  end

  def test_same_key_with_a_different_query_is_rejected
    app = CountingApp.new
    mw = build(app)
    consume(mw.call(env_for(key: "k", query: "a=1")))
    status, = consume(mw.call(env_for(key: "k", query: "a=2")))
    assert_equal 422, status
  end

  def test_request_that_is_still_running_gets_409
    inner_result = nil
    mw = nil
    app = CountingApp.new do |_env|
      # While the first request is executing, the client retries.
      inner_result = consume(mw.call(env_for(key: "k")))
      [201, { "content-type" => "text/plain" }, ["done"]]
    end
    mw = build(app)

    outer = consume(mw.call(env_for(key: "k")))

    assert_equal 201, outer[0]
    assert_equal 409, inner_result[0]
    assert_equal "1", inner_result[1]["retry-after"]
    assert_equal "idempotency_key_in_progress", json(inner_result[2]).dig("error", "code")
    assert_equal 1, app.calls

    # Once the first one finished, the retry is a normal replay.
    replay = consume(mw.call(env_for(key: "k")))
    assert_equal 201, replay[0]
    assert_equal "true", replay[1]["idempotent-replayed"]
  end

  # --- failures ---------------------------------------------------------------------

  def test_exception_releases_the_key_so_the_client_can_retry
    attempts = 0
    app = CountingApp.new do |_env|
      attempts += 1
      raise "boom" if attempts == 1

      [201, { "content-type" => "text/plain" }, ["ok"]]
    end
    mw = build(app)

    assert_raises(RuntimeError) { mw.call(env_for(key: "k")) }
    status, = consume(mw.call(env_for(key: "k")))
    assert_equal 201, status
    assert_equal 2, app.calls
  end

  def test_server_errors_are_not_saved
    app = CountingApp.new(status: 500, body: "oops")
    mw = build(app)
    2.times { assert_equal 500, consume(mw.call(env_for(key: "k")))[0] }
    assert_equal 2, app.calls
  end

  def test_retryable_statuses_are_not_saved
    [408, 425, 429].each do |code|
      app = CountingApp.new(status: code, body: "slow down")
      mw = build(app)
      2.times { consume(mw.call(env_for(key: "k"))) }
      assert_equal 2, app.calls, "status #{code} should not be saved"
    end
  end

  def test_incomplete_delivery_is_not_saved
    app = CountingApp.new { [201, { "content-type" => "text/plain" }, ["data"]] }
    mw = build(app)

    _s, _h, body = mw.call(env_for(key: "k"))
    body.close # server closed it without ever reading the body (client went away)

    status, = consume(mw.call(env_for(key: "k")))
    assert_equal 201, status
    assert_equal 2, app.calls
  end

  def test_client_disconnect_while_streaming_is_not_saved
    app = CountingApp.new { [201, { "content-type" => "text/plain" }, %w[a b c]] }
    mw = build(app)

    _s, _h, body = mw.call(env_for(key: "k"))
    assert_raises(IOError) do
      body.each { |_chunk| raise IOError, "client gone" }
    end
    body.close

    consume(mw.call(env_for(key: "k")))
    assert_equal 2, app.calls
  end

  def test_large_responses_are_delivered_but_not_saved
    big = "x" * 2_000
    app = CountingApp.new(body: big)
    mw = build(app, max_response_bytes: 1_000)

    first = consume(mw.call(env_for(key: "k")))
    assert_equal big, first[2]
    consume(mw.call(env_for(key: "k")))
    assert_equal 2, app.calls
  end

  def test_streaming_body_is_passed_through_and_saved
    closed = false
    body = Class.new do
      define_method(:initialize) { |on_close| @on_close = on_close }
      def each
        yield "part-1,"
        yield "part-2"
      end

      def close
        @on_close.call
      end
    end.new(-> { closed = true })

    app = CountingApp.new { [200, { "content-type" => "text/plain" }, body] }
    mw = build(app)

    first = consume(mw.call(env_for(key: "k")))
    assert_equal "part-1,part-2", first[2]
    assert closed, "the original body must be closed"

    replay = consume(mw.call(env_for(key: "k")))
    assert_equal "part-1,part-2", replay[2]
    assert_equal 1, app.calls
  end

  def test_file_bodies_are_not_saved
    file_body = Class.new do
      def each
        yield "file"
      end

      def to_path
        "/tmp/x"
      end
    end.new
    app = CountingApp.new { [200, { "content-type" => "text/plain" }, file_body] }
    mw = build(app)
    2.times { consume(mw.call(env_for(key: "k"))) }
    assert_equal 2, app.calls
  end

  # --- scoping ----------------------------------------------------------------------

  def test_different_credentials_never_share_keys
    app = CountingApp.new
    mw = build(app)
    consume(mw.call(env_for(key: "same", auth: "Bearer alice")))
    second = consume(mw.call(env_for(key: "same", auth: "Bearer bob")))
    assert_equal 2, app.calls
    assert_nil second[1]["idempotent-replayed"]
  end

  def test_same_credentials_share_keys
    app = CountingApp.new
    mw = build(app)
    2.times { consume(mw.call(env_for(key: "same", auth: "Bearer alice"))) }
    assert_equal 1, app.calls
  end

  def test_custom_scope
    app = CountingApp.new
    mw = build(app, scope: ->(env) { env["HTTP_X_TENANT"] })
    a = env_for(key: "k")
    a["HTTP_X_TENANT"] = "acme"
    b = env_for(key: "k")
    b["HTTP_X_TENANT"] = "globex"
    consume(mw.call(a))
    consume(mw.call(b))
    assert_equal 2, app.calls
  end

  def test_the_store_never_sees_raw_credentials
    seen = []
    store = IdempotencyGuard::Stores::Memory.new
    spy = Object.new
    spy.define_singleton_method(:claim) { |k, fp, t| seen << k; store.claim(k, fp, t) }
    spy.define_singleton_method(:complete) { |*a| store.complete(*a) }
    spy.define_singleton_method(:release) { |*a| store.release(*a) }
    consume(build(CountingApp.new, store: spy).call(env_for(key: "k", auth: "Bearer super-secret-token")))
    refute_match(/super-secret-token/, seen.join)
  end

  # --- store plug-in ----------------------------------------------------------------

  def test_works_with_the_cache_store
    clock = FakeClock.new
    store = IdempotencyGuard::Stores::CacheStore.new(FakeCache.new(clock))
    app = CountingApp.new
    mw = build(app, store: store)
    first = consume(mw.call(env_for(key: "k")))
    second = consume(mw.call(env_for(key: "k")))
    assert_equal 1, app.calls
    assert_equal first[2], second[2]
    assert_equal "true", second[1]["idempotent-replayed"]
  end

  # --- observability ----------------------------------------------------------------

  def test_instrumentation_events
    events = []
    app = CountingApp.new
    mw = build(app, instrument: ->(event, info) { events << [event, info[:key]] })
    consume(mw.call(env_for(key: "k")))
    consume(mw.call(env_for(key: "k")))
    consume(mw.call(env_for(key: "k", body: "different")))

    assert_equal [[:acquired, "k"], [:stored, "k"], [:replayed, "k"], [:mismatch, "k"]], events
  end

  def test_a_broken_instrument_hook_does_not_break_requests
    mw = build(CountingApp.new, instrument: ->(*) { raise "metrics down" })
    assert_equal 201, consume(mw.call(env_for(key: "k")))[0]
  end

  def test_store_failure_while_saving_does_not_break_the_response
    store = IdempotencyGuard::Stores::Memory.new
    store.define_singleton_method(:complete) { |*| raise "store down" }
    mw = build(CountingApp.new, store: store)
    status, _h, body = consume(mw.call(env_for(key: "k")))
    assert_equal 201, status
    refute_empty body
  end

  # --- concurrency ------------------------------------------------------------------

  def test_many_threads_with_one_key_execute_the_endpoint_exactly_once
    app = CountingApp.new do |_env|
      sleep 0.15 # a slow endpoint, so the retries overlap with the first request
      [201, { "content-type" => "text/plain" }, ["created"]]
    end
    mw = build(app)
    results = Queue.new

    threads = Array.new(15) do
      Thread.new { results << consume(mw.call(env_for(key: "race"))).first }
    end
    threads.each(&:join)

    statuses = Array.new(results.size) { results.pop }
    assert_equal 1, app.calls, "the endpoint must run exactly once"
    assert_equal 15, statuses.size
    assert(statuses.all? { |s| [201, 409].include?(s) }, "everyone gets 201 (owner or replay) or 409 (still running)")
    assert_operator statuses.count(201), :>=, 1
  end

  # --- configuration ----------------------------------------------------------------

  def test_configuration_is_validated
    app = CountingApp.new
    assert_raises(ArgumentError) { build(app, store: Object.new) }
    assert_raises(ArgumentError) { build(app, ttl: 0) }
    assert_raises(ArgumentError) { build(app, lock_ttl: -1) }
    assert_raises(ArgumentError) { build(app, max_response_bytes: 0) }
  end
end
