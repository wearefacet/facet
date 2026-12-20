# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Domain
    module Portable
      module Archive
        # Reads at most a fixed number of bytes from another IO. The extra
        # read probe distinguishes an exact-limit read from an over-limit
        # read. Errors carry the entry path and the current line.
        class LimitedIO < IO
          @limit : Int64
          @remaining : Int64
          @line : Int32 = 1

          def initialize(@source : IO, limit : Int64, @path : String, @kind : String)
            raise ArgumentError.new("Byte limit must not be negative") if limit < 0
            @limit = limit
            @remaining = limit
          end

          def read(slice : Bytes) : Int32
            return 0 if slice.empty?

            request = if @remaining >= slice.size.to_i64
                        slice.size
                      else
                        (@remaining + 1).to_i
                      end
            read = @source.read(slice[0, request])
            return 0 if read == 0

            if read.to_i64 > @remaining
              allowed = @remaining.to_i
              line = @line + count_newlines(slice[0, allowed])
              raise Archive::Error.new(
                "#{@path}: line #{line}: #{@kind} exceeds the #{@limit}-byte limit"
              )
            end

            @remaining -= read.to_i64
            @line += count_newlines(slice[0, read])
            read
          end

          def write(slice : Bytes) : NoReturn
            raise IO::Error.new("Can't write to a limited archive reader")
          end

          private def count_newlines(slice : Bytes) : Int32
            count = 0
            slice.each do |byte|
              count += 1 if byte == 0x0a
            end
            count
          end
        end
      end
    end
  end
end
