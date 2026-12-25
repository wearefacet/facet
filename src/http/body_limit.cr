# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "io"

module Facet
  module HTTP
    # Streaming byte limits for request bodies, multipart parts, and outbound
    # HTTP response bodies.
    #
    # `CappedIO` wraps a source IO and raises `LimitExceeded` as soon as the
    # total bytes consumed pass the cap. The multipart parser calls `peek`,
    # `skip`, `read_byte`, and `read` on its source, so wrapping the request
    # body bounds the whole multipart read — including the parser's own
    # delimiter draining. `abort!` poisons the wrapper so a later drain read
    # fails immediately instead of consuming more of the rejected body.
    #
    # Outbound response bodies use the same cap while streaming through
    # `read_capped` / `read_response`: `HTTP::Client::Response#body` buffers
    # the whole response before any caller-side truncation runs, which lets a
    # hostile receiver inflate process memory without bound.
    module BodyLimit
      # Default cap for a JSON request body on a regular API route.
      DEFAULT_JSON_BYTES = 1024_i64 * 1024

      # Cap for a list or QUERY request body.
      LIST_JSON_BYTES = 256_i64 * 1024

      # Cap for an OAuth JSON request body.
      OAUTH_JSON_BYTES = 64_i64 * 1024

      # Cap for a package registry JSON request body.
      PACKAGE_JSON_BYTES = 64_i64 * 1024

      # Global ceiling for a request body read through Kemal's parameter
      # parser. Streaming upload routes enforce their own caps.
      MAX_REQUEST_BYTES = 64_i64 * 1024 * 1024

      # Raised when a stream read or in-memory body passes its byte cap.
      class LimitExceeded < ::Exception
        getter limit : Int64

        def initialize(@limit : Int64, message : String? = nil)
          super(message || "Request body exceeds the maximum allowed size (#{@limit} bytes)")
        end
      end

      # IO wrapper enforcing a total consumed-byte cap.
      class CappedIO < IO
        getter total_read : Int64 = 0_i64
        @aborted_limit : Int64?

        def initialize(@io : IO, @max_bytes : Int64)
          @aborted_limit = nil
        end

        # Poisons the wrapper so every later read raises `LimitExceeded` with
        # the given cap (or the wrapper's own cap when omitted).
        def abort!(limit : Int64? = nil) : Nil
          @aborted_limit = limit || @max_bytes
        end

        def read(slice : Bytes) : Int32
          if aborted = @aborted_limit
            raise LimitExceeded.new(aborted)
          end

          remaining = @max_bytes - @total_read
          if remaining <= 0
            return 0 if eof?
            @aborted_limit = @max_bytes
            raise LimitExceeded.new(@max_bytes)
          end

          count = Math.min(slice.size.to_i64, remaining).to_i32
          read = @io.read(slice[0, count])
          @total_read += read.to_i64 if read > 0
          read
        end

        def write(slice : Bytes) : Nil
          raise IO::Error.new("CappedIO is read-only")
        end

        def peek : Bytes?
          @io.peek
        end

        private def eof? : Bool
          probe = Bytes.new(1)
          @io.read(probe) == 0
        end
      end

      # Reads up to `max_bytes` from `io` into a String and reports whether
      # the source had more bytes. At most `max_bytes + 1` bytes are consumed
      # from `io`, so a huge or endless stream is never buffered past the cap.
      def self.read_capped(io : IO, max_bytes : Int64) : NamedTuple(body: String, truncated: Bool)
        capped = CappedIO.new(io, max_bytes + 1)
        builder = String::Builder.new
        buffer_size = Math.min(max_bytes + 1, 65_536_i64).clamp(1_i64, 65_536_i64).to_i32
        buffer = Bytes.new(buffer_size)
        truncated = false
        loop do
          read = capped.read(buffer)
          break if read <= 0
          if builder.bytesize.to_i64 + read > max_bytes
            keep = (max_bytes - builder.bytesize.to_i64).to_i32
            builder.write(buffer[0, keep]) if keep > 0
            truncated = true
            break
          end
          builder.write(buffer[0, read])
        end
        {body: builder.to_s, truncated: truncated}
      end

      # Reads a full HTTP response body into a String, raising
      # `LimitExceeded` as soon as the body passes `max_bytes`.
      def self.read_response(io : IO, max_bytes : Int64, label : String = "Response body") : String
        result = read_capped(io, max_bytes)
        if result[:truncated]
          raise LimitExceeded.new(max_bytes, "#{label} exceeds the maximum allowed size (#{max_bytes} bytes)")
        end
        result[:body]
      end

      # Reads `io` fully into a String, raising `LimitExceeded` past
      # `max_bytes`.
      def self.read_string(io : IO, max_bytes : Int64) : String
        capped = CappedIO.new(io, max_bytes)
        String.build do |str|
          buf = Bytes.new(65_536)
          while (read = capped.read(buf)) > 0
            str.write(buf[0, read])
          end
        end
      end

      # Copies `io` to `dest`, raising `LimitExceeded` past `max_bytes`.
      # Returns the total bytes copied.
      def self.copy(io : IO, dest : IO, max_bytes : Int64) : Int64
        capped = CappedIO.new(io, max_bytes)
        buf = Bytes.new(65_536)
        total = 0_i64
        while (read = capped.read(buf)) > 0
          dest.write(buf[0, read])
          total += read.to_i64
        end
        total
      end
    end
  end
end
