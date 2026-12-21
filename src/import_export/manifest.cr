# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

module Facet
  module ImportExport
    # Positional row ids and id-provenance flags for one document import.
    # New jobs use a versioned header and one JSON object per line. Existing
    # jobs keep their JSON object with parallel `ids` and `supplied` arrays.
    module Manifest
      MAGIC = "FACET-IMPORT-MANIFEST\x00\x01"

      record Entry,
        id : String,
        supplied : Bool

      class Error < ::Exception
      end

      # One manifest input. The import service pulls one entry at a time.
      abstract class Reader
        getter row_count : Int32
        getter pairing_error : String?

        def initialize(@row_count : Int32, @pairing_error : String? = nil)
        end

        abstract def next_entry : Entry?
      end

      # Writes the sequential form to a seekable temporary file.
      class Writer
        def initialize(@file : File)
          @file.write(MAGIC.to_slice)
          @file.write_bytes(0_i64, IO::ByteFormat::BigEndian)
        end

        def add(id : String, supplied : Bool) : Nil
          JSON.build(@file) do |json|
            json.object do
              json.field "id", id
              json.field "supplied", supplied
            end
          end
          @file << "\n"
        end

        # Stores the final count in the fixed-width header and rewinds the
        # file for the artifact digest and upload passes.
        def finish(row_count : Int32) : Nil
          @file.flush
          @file.seek(MAGIC.bytesize)
          @file.write_bytes(row_count.to_i64, IO::ByteFormat::BigEndian)
          @file.flush
          @file.rewind
        end
      end

      # Reads the sequential form without building an entry array.
      class SequentialReader < Reader
        def initialize(@io : IO, row_count : Int32)
          super(row_count)
          @read = 0
        end

        def next_entry : Entry?
          line = @io.gets
          return nil if line.nil?
          if @read >= row_count
            raise Error.new("Import manifest carries more entries than its row count #{row_count}")
          end

          entry = parse_entry(line)
          @read += 1
          entry
        end

        private def parse_entry(line : String) : Entry
          parsed = JSON.parse(line)
          obj = parsed.as_h?
          raise Error.new("Import manifest entry must be a JSON object") if obj.nil?

          id = obj["id"]?.try(&.as_s?)
          raise Error.new("Import manifest carries a non-string id") if id.nil? || id.empty?
          supplied = obj["supplied"]?.try(&.as_bool?)
          raise Error.new("Import manifest carries a non-boolean supplied flag") if supplied.nil?

          Entry.new(id, supplied)
        rescue ex : JSON::ParseException
          raise Error.new("Import manifest is not valid JSON: #{ex.message}")
        end
      end

      # Compatibility reader for manifests queued before the sequential form.
      # Only these older jobs hold their two manifest arrays in memory.
      class LegacyReader < Reader
        def self.read(io : IO) : LegacyReader
          parsed = JSON.parse(io)
          obj = parsed.as_h?
          ids_raw = obj.try(&.["ids"]?)
          unless ids = ids_raw.try(&.as_a?)
            raise Error.new("Import manifest carries no ids array")
          end

          ids = ids.map do |value|
            id = value.as_s?
            raise Error.new("Import manifest carries a non-string id") if id.nil? || id.empty?
            id
          end

          supplied_raw = obj.try(&.["supplied"]?)
          unless flags = supplied_raw.try(&.as_a?)
            raise Error.new("Import manifest carries no supplied array")
          end
          supplied = flags.map do |value|
            flag = value.as_bool?
            raise Error.new("Import manifest carries a non-boolean supplied flag") if flag.nil?
            flag
          end

          unless ids.size == supplied.size
            raise Error.new("Import manifest pairs #{ids.size} ids with #{supplied.size} supplied flags")
          end
          new(ids, supplied)
        rescue ex : JSON::ParseException
          raise Error.new("Import manifest is not valid JSON: #{ex.message}")
        end

        protected def initialize(@ids : Array(String), @supplied : Array(Bool))
          super(@ids.size)
          @index = 0
        end

        def next_entry : Entry?
          return nil if @index >= @ids.size
          entry = Entry.new(@ids[@index], @supplied[@index])
          @index += 1
          entry
        end
      end

      # Adapter for the existing string/array service API.
      class ArrayReader < Reader
        def initialize(@ids : Array(String), @supplied : Array(Bool))
          error = unless @ids.size == @supplied.size
            "Manifest pairs #{@ids.size} ids with #{@supplied.size} supplied flags"
          end
          super(@ids.size, error)
          @index = 0
        end

        def next_entry : Entry?
          return nil if @index >= @ids.size
          entry = Entry.new(@ids[@index], @supplied[@index])
          @index += 1
          entry
        end
      end

      # Detects the versioned header. A short or different prefix rewinds the
      # input and selects the legacy JSON reader.
      def self.open(io : IO) : Reader
        magic = Bytes.new(MAGIC.bytesize)
        read = io.read_fully?(magic)
        if read == MAGIC.bytesize && magic == MAGIC.to_slice
          count = io.read_bytes(Int64, IO::ByteFormat::BigEndian)
          if count < 0 || count > Int32::MAX
            raise Error.new("Import manifest carries an invalid row count")
          end
          SequentialReader.new(io, count.to_i32)
        else
          io.rewind
          LegacyReader.read(io)
        end
      rescue IO::EOFError
        raise Error.new("Import manifest is truncated")
      end
    end
  end
end
