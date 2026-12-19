# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "idempotency_guard"
require "minitest/autorun"
require "stringio"
require "json"

class FakeClock
  attr_accessor :now

  def initialize(now = 0.0)
    @now = now
  end

  def call
    @now
  end

  def advance(seconds)
    @now += seconds
  end
end

# Minimal cache with the interface CacheStore expects.
class FakeCache
  def initialize(clock)
    @clock = clock
    @data = {}
    @mutex = Mutex.new
  end

  def read(key)
    @mutex.synchronize { live(key) }
  end

  def write(key, value, expires_in: nil, unless_exist: false)
    @mutex.synchronize do
      return false if unless_exist && live(key)

      @data[key] = [value, expires_in ? @clock.call + expires_in : nil]
      true
    end
  end

  def delete(key)
    @mutex.synchronize { @data.delete(key) }
  end

  private

  def live(key)
    value, expires_at = @data[key]
    return nil if value.nil?
    return value if expires_at.nil? || expires_at > @clock.call

    @data.delete(key)
    nil
  end
end

module RackHelpers
  def env_for(method: "POST", path: "/payments", body: "", key: nil, auth: nil, query: "")
    env = {
      "REQUEST_METHOD" => method,
      "PATH_INFO" => path,
      "SCRIPT_NAME" => "",
      "QUERY_STRING" => query,
      "rack.input" => StringIO.new(body)
    }
    env["HTTP_IDEMPOTENCY_KEY"] = key if key
    env["HTTP_AUTHORIZATION"] = auth if auth
    env
  end

  # Runs the response body the way a real server does: each, then close.
  def consume(response)
    status, headers, body = response
    chunks = []
    body.each { |chunk| chunk.is_a?(String) ? chunks << chunk : nil }
    body.close if body.respond_to?(:close)
    [status, headers, chunks.join]
  end

  # An app that counts how often it really runs.
  class CountingApp
    attr_reader :calls, :last_input

    def initialize(status: 201, headers: nil, body: nil, &block)
      @status = status
      @headers = headers || { "content-type" => "application/json" }
      @body = body
      @block = block
      @calls = 0
      @mutex = Mutex.new
    end

    def call(env)
      @mutex.synchronize { @calls += 1 }
      @last_input = env["rack.input"].read
      env["rack.input"].rewind
      return @block.call(env) if @block

      payload = @body || %({"id":#{@calls}})
      [@status, @headers.dup, [payload]]
    end
  end
end
