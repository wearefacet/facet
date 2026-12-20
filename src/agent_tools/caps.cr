# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "base64"
require "json"
require "../config"
require "../util/pagination"
require "./errors"

module Facet
  module AgentTools
    # Response-byte accounting and continuation cursors for tool results.
    #
    # The bounded encoder stops writing as soon as the configured byte cap is
    # passed. The row accumulator uses it while rows are added, so an
    # oversized row is never retained as a successful response. A payload
    # that fits is returned unchanged.
    module Caps
      # An offset cursor resumes at the first row that was not returned.
      record OffsetCursor,
        offset : Int32,
        items : Int32

      # An IO writer that bounds the encoded JSON allocation as well as the
      # encoded byte count. JSON serialization stops at the first write that
      # would cross the cap.
      class BoundedWriter < IO
        class LimitExceeded < Exception
        end

        def initialize(@io : IO::Memory, @cap : Int64)
          @written = 0_i64
        end

        def read(slice : Bytes) : Int32
          raise IO::Error.new("BoundedWriter is write-only")
        end

        def write(slice : Bytes) : Nil
          if @written + slice.size.to_i64 > @cap
            raise LimitExceeded.new("Encoded JSON exceeds #{@cap} bytes")
          end
          @io.write(slice)
          @written += slice.size.to_i64
        end
      end

      # Encodes a value without allocating more than `cap` bytes. `nil`
      # means that the encoded value crossed the cap.
      def self.bounded_json(value : T, cap : Int32) : String? forall T
        return nil if cap < 0

        io = IO::Memory.new
        writer = BoundedWriter.new(io, cap.to_i64)
        begin
          value.to_json(writer)
        rescue BoundedWriter::LimitExceeded
          return nil
        end
        io.to_s
      end

      # Returns the payload unchanged when it fits. Every tool path can use
      # this method as a final central guard, including payloads without a
      # row array or a continuation contract.
      def self.enforce_response_cap(payload : T) : T forall T
        cap = Facet::Config.instance.mcp.max_response_bytes
        return payload unless bounded_json(payload, cap).nil?

        raise Capped.new("Tool response exceeds mcp.max_response_bytes (#{cap} bytes)", cap)
      end

      # Encodes an offset and its page size. The offset is the first omitted
      # row, not the next original page number.
      def self.encode_offset_cursor(offset : Int64, items : Int32) : String
        unless offset >= 0 && offset <= Util::Pagination::MAX_OFFSET && items > 0
          raise ArgumentError.new("Invalid offset cursor")
        end
        Base64.urlsafe_encode({v: 1, offset: offset, items: items.to_i64}.to_json, padding: false)
      end

      # Builds a server-generated continuation or raises `Capped` when the
      # next offset cannot be represented by the list service.
      def self.cursor_at(offset : Int32, items : Int32, kept : Int32) : String
        encode_offset_cursor(offset.to_i64 + kept.to_i64, items)
      rescue ArgumentError
        cap = Facet::Config.instance.mcp.max_response_bytes
        raise Capped.new("The next row offset exceeds the list pagination limit", cap)
      end

      # Decodes a strict, URL-safe offset cursor. Malformed input is a tool
      # validation error, never a silent restart at page one.
      def self.decode_offset_cursor(raw : String) : OffsetCursor
        data = decode_cursor_data(raw)
        raise invalid_cursor unless data.size == 3

        version = data["v"]?.try(&.as_i64?)
        offset = data["offset"]?.try(&.as_i64?)
        items = data["items"]?.try(&.as_i64?)
        unless version == 1 && offset && items
          raise invalid_cursor
        end
        unless offset >= 0 && offset <= Util::Pagination::MAX_OFFSET &&
               items > 0 && items <= Int32::MAX
          raise invalid_cursor
        end
        OffsetCursor.new(offset: offset.to_i32, items: items.to_i32)
      end

      private def self.decode_cursor_data(raw : String) : Hash(String, JSON::Any)
        decoded = Base64.decode_string(raw)
        raise invalid_cursor unless Base64.urlsafe_encode(decoded, padding: false) == raw
        data = JSON.parse(decoded).as_h?
        raise invalid_cursor unless data
        data
      rescue ArgumentError | JSON::Error
        raise invalid_cursor
      end

      private def self.invalid_cursor : InvalidParams
        InvalidParams.new("Invalid offset cursor", data: AgentTools.invalid_params_data("cursor"))
      end

      # Builds a row envelope incrementally. `payload` starts with an empty
      # `data` array and the final metadata. The original object is returned
      # when all rows and all response fields fit, preserving its JSON bytes.
      class RowAccumulator
        @resolved : Hash(String, JSON::Any)?
        @offset : Int32?
        @items : Int32?

        def initialize(
          @payload : Hash(String, JSON::Any),
          @row_urns : Array(Array(String))?,
          @offset : Int32?,
          @items : Int32?,
        )
          @cap = Facet::Config.instance.mcp.max_response_bytes
          @meta = @payload["meta"]?.try(&.as_h?) || {} of String => JSON::Any
          @resolved = @payload["resolved"]?.try(&.as_h?)
          @rows = [] of JSON::Any
          @overflow = false
        end

        # Adds one row if the current prefix still fits. `false` marks the
        # first omitted row and stops the caller's retention loop.
        def add(row : JSON::Any) : Bool
          return false if @overflow

          @rows << row
          if fits?(candidate(@rows, truncated: false))
            true
          else
            @rows.pop
            @overflow = true
            false
          end
        end

        # Finishes the envelope. If the complete payload did not fit, at
        # least one row must be omitted and a resumable offset must exist.
        def finish(total_rows : Int32) : Hash(String, JSON::Any)
          if !@overflow && @rows.size == total_rows
            @payload["data"] = JSON::Any.new(@rows)
            return @payload if fits?(@payload)
            @overflow = true
          end

          # A complete but over-cap prefix cannot be labelled as truncated
          # without omitting a row. Remove one row before making a cursor.
          @rows.pop if @rows.size >= total_rows && !@rows.empty?
          raise no_fit_error if @rows.empty?
          unless @offset && @items
            cap = @cap
            raise Capped.new("Tool response exceeds mcp.max_response_bytes (#{cap} bytes) and has no resumable cursor", cap)
          end

          until @rows.empty?
            candidate = candidate(@rows, truncated: true)
            return candidate if fits?(candidate)
            @rows.pop
          end
          raise no_fit_error
        end

        private def fits?(value : Hash(String, JSON::Any)) : Bool
          !Caps.bounded_json(value, @cap).nil?
        end

        private def candidate(rows : Array(JSON::Any), truncated : Bool) : Hash(String, JSON::Any)
          result = @payload.dup
          result["data"] = JSON::Any.new(rows)
          result["meta"] = JSON::Any.new(truncated ? truncated_meta(rows.size) : @meta)
          unless @resolved.nil?
            result["resolved"] = JSON::Any.new(resolved_for(rows))
          end
          result
        end

        private def resolved_for(rows : Array(JSON::Any)) : Hash(String, JSON::Any)
          resolved = @resolved
          return {} of String => JSON::Any unless resolved
          urns = @row_urns
          return resolved unless urns

          keep = urns.first(rows.size).flatten.to_set
          resolved.select { |urn, _value| keep.includes?(urn) }
        end

        private def truncated_meta(kept : Int32) : Hash(String, JSON::Any)
          meta = @meta.dup
          meta["items"] = JSON::Any.new(kept.to_i64) if meta.has_key?("items")
          meta["total"] = JSON::Any.new(kept.to_i64) if meta.has_key?("total")
          meta["truncated"] = JSON::Any.new(true)
          meta["next_cursor"] = JSON::Any.new(next_cursor(kept))
          meta
        end

        private def next_cursor(kept : Int32) : String?
          offset = @offset
          items = @items
          return nil unless offset && items
          Caps.cursor_at(offset, items, kept)
        end

        private def no_fit_error : Capped
          Capped.new("One row cannot fit within mcp.max_response_bytes (#{@cap} bytes)", @cap)
        end
      end

      # Compatibility entry point for the existing tool handlers. New row
      # builders should use `RowAccumulator` directly. Without an offset and
      # page size, an over-cap payload raises instead of losing rows.
      def self.apply_response_caps(
        payload : Hash(String, JSON::Any),
        page : Int32,
        row_urns : Array(Array(String))? = nil,
        offset : Int32? = nil,
        items : Int32? = nil,
      ) : Hash(String, JSON::Any)
        cap = Facet::Config.instance.mcp.max_response_bytes
        return payload unless bounded_json(payload, cap).nil?

        data = payload["data"]?.try(&.as_a?)
        requested_offset = offset || (items ? Util::Pagination.offset(page, items) : nil)
        unless data && requested_offset && items
          raise Capped.new("Tool response exceeds mcp.max_response_bytes (#{cap} bytes) and has no resumable cursor", cap)
        end

        template = payload.dup
        template["data"] = JSON::Any.new([] of JSON::Any)
        accumulator = RowAccumulator.new(template, row_urns, requested_offset, items)
        data.each do |row|
          break unless accumulator.add(row)
        end
        accumulator.finish(data.size)
      end
    end
  end
end
