# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Domain
    module Portable
      module Archive
        # Shared entry-count and expanded-byte accounting for one archive.
        # A copy consumes bytes before it writes them to the output.
        class ExpansionBudget
          COPY_BUFFER_SIZE = 65_536

          getter entries : Int32 = 0
          getter bytes : Int64 = 0_i64

          def initialize(@archive_path : String, @max_entries : Int32, @max_bytes : Int64)
            raise ArgumentError.new("Archive entry limit must not be negative") if @max_entries < 0
            raise ArgumentError.new("Archive byte limit must not be negative") if @max_bytes < 0
          end

          def entry(path : String) : Nil
            @entries += 1
            return if @entries <= @max_entries
            raise Archive::Error.new(
              "#{display(path)}: archive entry count exceeds the #{@max_entries}-entry limit"
            )
          end

          def consume(path : String, amount : Int64) : Nil
            raise Archive::Error.new("#{display(path)}: negative archive entry size") if amount < 0
            if amount > remaining
              raise Archive::Error.new(
                "#{display(path)}: expanded archive exceeds the #{@max_bytes}-byte limit"
              )
            end
            @bytes += amount
          end

          def copy(io : IO, path : String, output : IO? = nil) : Int64
            total = 0_i64
            buffer = Bytes.new(COPY_BUFFER_SIZE)
            loop do
              request = if remaining >= buffer.size.to_i64
                          buffer.size
                        else
                          (remaining + 1).to_i
                        end
              read = io.read(buffer[0, request])
              break if read == 0
              consume(path, read.to_i64)
              output.try(&.write(buffer[0, read]))
              total += read.to_i64
            end
            total
          end

          def skip(io : IO, path : String, amount : Int64) : Nil
            consume(path, amount)
            left = amount
            buffer = Bytes.new(COPY_BUFFER_SIZE)
            while left > 0
              request = Math.min(left, buffer.size.to_i64).to_i
              read = io.read(buffer[0, request])
              raise Archive::Error.new("#{display(path)}: truncated tar entry") if read == 0
              left -= read.to_i64
            end
          end

          private def remaining : Int64
            @max_bytes - @bytes
          end

          private def display(path : String) : String
            "#{@archive_path}!#{path}"
          end
        end
      end
    end
  end
end
