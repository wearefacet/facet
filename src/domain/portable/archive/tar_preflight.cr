# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "compress/gzip"

module Facet
  module Domain
    module Portable
      module Archive
        # Reads tar headers without extracting files. The system tar still
        # performs the extraction after this pass accepts the archive.
        class TarPreflight
          BLOCK_SIZE = 512
          PAX_LOCAL  = 'x'.ord.to_u8
          PAX_GLOBAL = 'g'.ord.to_u8
          LONG_NAME  = 'L'.ord.to_u8
          LONG_LINK  = 'K'.ord.to_u8
          HARD_LINK  = '1'.ord.to_u8
          SYMLINK    = '2'.ord.to_u8
          DIRECTORY  = '5'.ord.to_u8
          SPARSE     = 'S'.ord.to_u8
          SPACE      = ' '.ord.to_u8
          NEWLINE    = '\n'.ord.to_u8
          EQUALS     = '='.ord.to_u8

          @pending_pax : Hash(String, String)
          @global_pax : Hash(String, String)
          @long_name : String? = nil
          @long_link : String? = nil

          def self.check(path : String, budget : ExpansionBudget, metadata_limit : Int64) : Nil
            raise ArgumentError.new("Metadata byte limit must not be negative") if metadata_limit < 0
            File.open(path, "rb") do |file|
              gzip = Compress::Gzip::Reader.new(file)
              begin
                new(gzip, path, budget, metadata_limit).run
              ensure
                gzip.close
              end
            end
          rescue ex : Compress::Gzip::Error | Compress::Deflate::Error | IO::EOFError
            raise Archive::Error.new("Unreadable tarball: #{ex.message}")
          end

          def initialize(
            @io : IO,
            @archive_path : String,
            @budget : ExpansionBudget,
            @metadata_limit : Int64,
          )
            @pending_pax = {} of String => String
            @global_pax = {} of String => String
          end

          def run : Nil
            header = Bytes.new(BLOCK_SIZE)
            loop do
              break unless read_header(header)
              break if zero_block?(header)
              read_entry(header)
            end
          end

          private def read_entry(header : Bytes) : Nil
            raw_name = header_name(header)
            path = Archive.safe_entry_name(raw_name, "tar")
            size = parse_size(header, path)
            type = header[156]
            @budget.entry(path)

            case type
            when PAX_LOCAL
              @pending_pax.merge!(read_pax(path, size))
            when PAX_GLOBAL
              @global_pax.merge!(read_pax(path, size))
            when LONG_NAME
              @long_name = read_metadata(path, size).split('\0').first
            when LONG_LINK
              @long_link = read_metadata(path, size).split('\0').first
            when SPARSE
              raise Archive::Error.new("#{display(path)}: sparse tar entries are not supported")
            else
              read_file_entry(header, raw_name, path, size, type)
            end
          end

          private def read_file_entry(
            header : Bytes,
            raw_name : String,
            path : String,
            header_size : Int64,
            type : UInt8,
          ) : Nil
            name = @pending_pax["path"]? || @long_name || raw_name
            safe_name = Archive.safe_entry_name(name, "tar")
            size = header_size
            if regular_type?(type) || type == DIRECTORY
              size = effective_size(path, header_size)
            elsif type == HARD_LINK || type == SYMLINK
              validate_link_target(header, path)
            else
              raise Archive::Error.new(
                "#{display(path)}: unsupported tar entry type #{type}; " \
                "only regular files, directories, and safe links are allowed"
              )
            end

            @budget.skip(@io, safe_name, size)
            skip_padding(safe_name, size)
            clear_pending
          end

          private def validate_link_target(header : Bytes, path : String) : Nil
            target = @pending_pax["linkpath"]? || @global_pax["linkpath"]? ||
                     @long_link || field_string(header[157, 100])
            Archive.safe_entry_name(target, "tar link")
          rescue ex : Archive::Error
            raise Archive::Error.new("#{display(path)}: #{ex.message}")
          end

          private def regular_type?(type : UInt8) : Bool
            type == 0_u8 || type == '0'.ord.to_u8 || type == '7'.ord.to_u8
          end

          private def clear_pending : Nil
            @pending_pax.clear
            @long_name = nil
            @long_link = nil
          end

          private def effective_size(path : String, header_size : Int64) : Int64
            raw = @pending_pax["size"]? || @global_pax["size"]?
            return header_size unless raw
            value = raw.to_i64?
            if value.nil? || value < 0
              raise Archive::Error.new("#{display(path)}: invalid PAX size #{raw.inspect}")
            end
            value
          end

          private def read_pax(path : String, size : Int64) : Hash(String, String)
            raw = read_metadata(path, size)
            result = {} of String => String
            bytes = raw.to_slice
            offset = 0
            while offset < bytes.size
              space = bytes[offset, bytes.size - offset].index(SPACE)
              invalid_pax(path) unless space
              space_index = offset + space
              length = String.new(bytes[offset, space]).to_i?
              invalid_pax(path) if length.nil? || length <= 0
              record_end = offset + length
              invalid_pax(path) if record_end > bytes.size || record_end <= space_index + 1
              invalid_pax(path) unless bytes[record_end - 1] == NEWLINE

              content_start = space_index + 1
              content_end = record_end - 1
              content = bytes[content_start, content_end - content_start]
              equals = content.index(EQUALS)
              invalid_pax(path) unless equals
              key = String.new(content[0, equals])
              value = String.new(content[equals + 1, content.size - equals - 1])
              if key.starts_with?("GNU.sparse.")
                raise Archive::Error.new("#{display(path)}: sparse tar entries are not supported")
              end
              result[key] = value
              offset = record_end
            end
            result
          end

          private def invalid_pax(path : String) : NoReturn
            raise Archive::Error.new("#{display(path)}: invalid PAX metadata")
          end

          private def read_metadata(path : String, size : Int64) : String
            if size > @metadata_limit || size > Int32::MAX
              raise Archive::Error.new(
                "#{display(path)}: tar metadata exceeds the #{@metadata_limit}-byte limit"
              )
            end
            @budget.consume(path, size)
            bytes = Bytes.new(size.to_i)
            read_exactly(bytes, path)
            skip_padding(path, size)
            String.new(bytes)
          end

          private def read_header(header : Bytes) : Bool
            offset = 0
            while offset < BLOCK_SIZE
              read = @io.read(header[offset, BLOCK_SIZE - offset])
              if read == 0
                return false if offset == 0
                raise Archive::Error.new("#{@archive_path}: truncated tar header")
              end
              offset += read
            end
            true
          end

          private def read_exactly(bytes : Bytes, path : String) : Nil
            offset = 0
            while offset < bytes.size
              read = @io.read(bytes[offset, bytes.size - offset])
              raise Archive::Error.new("#{display(path)}: truncated tar metadata") if read == 0
              offset += read
            end
          end

          private def skip_padding(path : String, size : Int64) : Nil
            padding = (BLOCK_SIZE - size % BLOCK_SIZE) % BLOCK_SIZE
            return if padding == 0
            bytes = Bytes.new(padding.to_i)
            offset = 0
            while offset < bytes.size
              read = @io.read(bytes[offset, bytes.size - offset])
              raise Archive::Error.new("#{display(path)}: truncated tar padding") if read == 0
              offset += read
            end
          end

          private def zero_block?(header : Bytes) : Bool
            header.all? { |byte| byte == 0_u8 }
          end

          private def header_name(header : Bytes) : String
            name = field_string(header[0, 100])
            return name unless String.new(header[257, 5]) == "ustar"
            prefix = field_string(header[345, 155])
            prefix.empty? ? name : "#{prefix}/#{name}"
          end

          private def field_string(field : Bytes) : String
            length = field.index(0_u8) || field.size
            String.new(field[0, length])
          end

          private def parse_size(header : Bytes, path : String) : Int64
            field = header[124, 12]
            return base256_size(field, path) if (field[0] & 0x80) != 0
            raw = field_string(field).strip
            return 0_i64 if raw.empty?

            value = 0_i64
            raw.each_char do |char|
              unless char >= '0' && char <= '7'
                raise Archive::Error.new("#{display(path)}: invalid tar entry size")
              end
              digit = char.ord - '0'.ord
              if value > (Int64::MAX - digit) // 8
                raise Archive::Error.new("#{display(path)}: tar entry size is too large")
              end
              value = value * 8 + digit
            end
            value
          end

          private def base256_size(field : Bytes, path : String) : Int64
            if (field[0] & 0x40) != 0
              raise Archive::Error.new("#{display(path)}: negative tar entry size")
            end
            value = (field[0] & 0x7f).to_i64
            field[1, field.size - 1].each do |byte|
              if value > (Int64::MAX - byte) // 256
                raise Archive::Error.new("#{display(path)}: tar entry size is too large")
              end
              value = value * 256 + byte
            end
            value
          end

          private def display(path : String) : String
            "#{@archive_path}!#{path}"
          end
        end
      end
    end
  end
end
