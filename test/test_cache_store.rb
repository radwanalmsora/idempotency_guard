# frozen_string_literal: true

require_relative "test_helper"

class TestCacheStore < Minitest::Test
  def setup
    @clock = FakeClock.new
    @store = IdempotencyGuard::Stores::CacheStore.new(FakeCache.new(@clock))
  end

  def test_full_lifecycle
    assert_equal [:acquired, nil], @store.claim("k", "fp", 30)
    assert_equal [:in_progress, nil], @store.claim("k", "fp", 30)
    assert_equal [:mismatch, nil], @store.claim("k", "other", 30)

    response = { "status" => 201, "headers" => {}, "body" => "ok" }
    @store.complete("k", "fp", response, 100)
    assert_equal [:completed, response], @store.claim("k", "fp", 30)
    assert_equal [:mismatch, nil], @store.claim("k", "other", 30)

    @store.release("k")
    assert_equal :acquired, @store.claim("k", "fp", 30).first
  end

  def test_lock_and_entry_expire
    @store.claim("k", "fp", 30)
    @clock.advance(31)
    assert_equal :acquired, @store.claim("k", "fp", 30).first
  end

  def test_only_one_thread_can_acquire_a_key
    results = Queue.new
    Array.new(20) { Thread.new { results << @store.claim("k", "fp", 30).first } }.each(&:join)
    states = Array.new(results.size) { results.pop }
    assert_equal 1, states.count(:acquired)
  end

  def test_requires_a_cache_like_object
    assert_raises(ArgumentError) { IdempotencyGuard::Stores::CacheStore.new(Object.new) }
  end
end
