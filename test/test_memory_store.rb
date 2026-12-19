# frozen_string_literal: true

require_relative "test_helper"

class TestMemoryStore < Minitest::Test
  def setup
    @clock = FakeClock.new
    @store = IdempotencyGuard::Stores::Memory.new(clock: @clock)
  end

  def test_first_claim_is_acquired
    assert_equal [:acquired, nil], @store.claim("k", "fp", 30)
  end

  def test_second_claim_while_processing_is_in_progress
    @store.claim("k", "fp", 30)
    assert_equal [:in_progress, nil], @store.claim("k", "fp", 30)
  end

  def test_different_fingerprint_is_a_mismatch
    @store.claim("k", "fp", 30)
    assert_equal [:mismatch, nil], @store.claim("k", "other", 30)
  end

  def test_completed_response_is_returned
    @store.claim("k", "fp", 30)
    @store.complete("k", "fp", { "status" => 201 }, 100)
    assert_equal [:completed, { "status" => 201 }], @store.claim("k", "fp", 30)
  end

  def test_release_frees_the_key
    @store.claim("k", "fp", 30)
    @store.release("k")
    assert_equal :acquired, @store.claim("k", "fp", 30).first
  end

  def test_lock_expires_so_a_crashed_request_cannot_block_forever
    @store.claim("k", "fp", 30)
    @clock.advance(31)
    assert_equal :acquired, @store.claim("k", "fp", 30).first
  end

  def test_completed_entry_expires_after_ttl
    @store.claim("k", "fp", 30)
    @store.complete("k", "fp", { "status" => 201 }, 100)
    @clock.advance(99)
    assert_equal :completed, @store.claim("k", "fp", 30).first
    @clock.advance(2)
    assert_equal :acquired, @store.claim("k", "fp", 30).first
  end

  def test_size_ignores_expired_entries_and_purge_removes_them
    @store.claim("a", "fp", 10)
    @store.claim("b", "fp", 100)
    @clock.advance(20)
    assert_equal 1, @store.size
    @store.purge
    assert_equal 1, @store.size
  end

  def test_max_entries_evicts_the_oldest
    store = IdempotencyGuard::Stores::Memory.new(max_entries: 2, clock: @clock)
    store.claim("a", "fp", 100)
    store.claim("b", "fp", 100)
    store.claim("c", "fp", 100)
    assert_equal 2, store.size
    assert_equal :acquired, store.claim("a", "fp", 100).first
  end

  def test_only_one_thread_can_acquire_a_key
    store = IdempotencyGuard::Stores::Memory.new
    results = Queue.new
    Array.new(30) { Thread.new { results << store.claim("k", "fp", 30).first } }.each(&:join)
    states = Array.new(results.size) { results.pop }
    assert_equal 1, states.count(:acquired)
    assert_equal 29, states.count(:in_progress)
  end

  def test_rejects_bad_max_entries
    assert_raises(ArgumentError) { IdempotencyGuard::Stores::Memory.new(max_entries: 0) }
  end
end
