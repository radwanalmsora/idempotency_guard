# frozen_string_literal: true

module IdempotencyGuard
  # Wraps a Rack response body. It streams chunks to the client untouched while keeping a copy,
  # and when the server calls #close it reports the copy, but only if the whole body was
  # delivered and it stayed under the size limit. Otherwise it reports nil.
  class RecordingBody
    def initialize(inner, limit, &on_finish)
      @inner = inner
      @limit = limit
      @on_finish = on_finish
      @buffer = String.new(encoding: Encoding::BINARY)
      @overflow = false
      @complete = false
      @finished = false
    end

    def each
      @inner.each do |chunk|
        record(chunk)
        yield chunk
      end
      @complete = true
    end

    def close
      @inner.close if @inner.respond_to?(:close)
    ensure
      finish
    end

    private

    def record(chunk)
      return if @overflow

      bytes = chunk.to_s.b
      if @buffer.bytesize + bytes.bytesize > @limit
        @overflow = true
        @buffer = String.new(encoding: Encoding::BINARY)
      else
        @buffer << bytes
      end
    end

    def finish
      return if @finished

      @finished = true
      @on_finish.call(@complete && !@overflow ? @buffer : nil)
    end
  end
end
