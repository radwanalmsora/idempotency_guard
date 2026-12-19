# frozen_string_literal: true

require_relative "test_helper"

begin
  require "rack"
  require "rack/lint"
  require "rack/mock"
  RACK_AVAILABLE = true
rescue LoadError
  RACK_AVAILABLE = false
end

# Runs the middleware through the real Rack::Lint to prove it follows the Rack spec.
class TestRackIntegration < Minitest::Test
  def setup
    skip "rack is not installed" unless RACK_AVAILABLE

    @calls = 0
    app = lambda do |env|
      @calls += 1
      body = env["rack.input"].read
      [201, { "content-type" => "application/json", "content-length" => (body.bytesize + 2).to_s }, ["[#{body}]"]]
    end
    guarded = IdempotencyGuard::Middleware.new(app)
    @stack = Rack::Lint.new(guarded)
    @request = Rack::MockRequest.new(@stack)
  end

  def test_replay_works_end_to_end_and_passes_lint
    first = @request.post("/orders", "HTTP_IDEMPOTENCY_KEY" => "order-1", :input => "42")
    second = @request.post("/orders", "HTTP_IDEMPOTENCY_KEY" => "order-1", :input => "42")

    assert_equal 201, first.status
    assert_equal "[42]", first.body
    assert_equal first.body, second.body
    assert_equal "true", second.headers["idempotent-replayed"]
    assert_equal 1, @calls
  end

  def test_error_responses_pass_lint
    @request.post("/orders", "HTTP_IDEMPOTENCY_KEY" => "order-2", :input => "1")
    clash = @request.post("/orders", "HTTP_IDEMPOTENCY_KEY" => "order-2", :input => "2")
    bad = @request.post("/orders", "HTTP_IDEMPOTENCY_KEY" => "bad key")

    assert_equal 422, clash.status
    assert_equal 400, bad.status
  end

  def test_non_protected_requests_pass_lint
    assert_equal 201, @request.post("/orders", :input => "7").status
  end
end
