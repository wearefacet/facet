# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Domain
    module Portable
      module Archive
        # Reads the zip end records before the stdlib loads the central
        # directory. The read stays bounded by the zip comment limit.
        class ZipPreflight
          EOCD_SIZE               = 22
          ZIP64_EOCD_SIZE         = 56
          LOCATOR_SIZE            = 20
          EOCD_SIGNATURE          = Bytes[0x50, 0x4b, 0x05, 0x06]
          ZIP64_EOCD_SIGNATURE    = Bytes[0x50, 0x4b, 0x06, 0x06]
          ZIP64_LOCATOR_SIGNATURE = Bytes[0x50, 0x4b, 0x06, 0x07]

          def self.check_entry_count(path : String, max_entries : Int32) : Nil
            raise ArgumentError.new("Archive entry limit must not be negative") if max_entries < 0
            file_size = File.size(path)
            return if file_size < EOCD_SIZE
            tail_size = Math.min(file_size, EOCD_SIZE + UInt16::MAX).to_i

            File.open(path, "rb") do |file|
              file.seek(file_size - tail_size)
              tail = Bytes.new(tail_size)
              file.read_fully(tail)
              eocd = find_eocd(tail)
              return unless eocd

              count = read_u64(tail, eocd + 10, 2)
              if count == UInt16::MAX
                count = zip64_entry_count(path, file, tail, eocd)
              end
              if count > max_entries.to_u64
                raise Archive::Error.new(
                  "#{path}: archive entry count exceeds the #{max_entries}-entry limit"
                )
              end
            end
          end

          private def self.find_eocd(tail : Bytes) : Int32?
            index = tail.size - EOCD_SIZE
            while index >= 0
              if tail[index, 4] == EOCD_SIGNATURE
                comment_size = read_u64(tail, index + 20, 2)
                return index if index + EOCD_SIZE + comment_size == tail.size
              end
              index -= 1
            end
            nil
          end

          private def self.zip64_entry_count(
            path : String,
            file : File,
            tail : Bytes,
            eocd : Int32,
          ) : UInt64
            locator = eocd - LOCATOR_SIZE
            return UInt16::MAX.to_u64 if locator < 0
            return UInt16::MAX.to_u64 unless tail[locator, 4] == ZIP64_LOCATOR_SIGNATURE

            offset = read_u64(tail, locator + 8, 8)
            if offset > Int64::MAX.to_u64 || offset + ZIP64_EOCD_SIZE > File.size(path).to_u64
              raise Archive::Error.new("#{path}: invalid zip64 end record")
            end
            file.seek(offset.to_i64)
            header = Bytes.new(ZIP64_EOCD_SIZE)
            file.read_fully(header)
            unless header[0, 4] == ZIP64_EOCD_SIGNATURE
              raise Archive::Error.new("#{path}: invalid zip64 end record")
            end
            read_u64(header, 32, 8)
          rescue IO::EOFError
            raise Archive::Error.new("#{path}: truncated zip64 end record")
          end

          private def self.read_u64(bytes : Bytes, offset : Int32, size : Int32) : UInt64
            value = 0_u64
            size.times do |index|
              value |= bytes[offset + index].to_u64 << (index * 8)
            end
            value
          end
        end
      end
    end
  end
end
