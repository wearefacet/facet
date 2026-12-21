# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "base64"
require "json"

module Facet
  module Util
    # Encodes one timestamp-and-ID keyset position for a named list scope.
    module KeysetCursor
      class InvalidCursor < Exception
      end

      record Cursor,
        timestamp : Time,
        id : String

      def self.encode(scope : String, timestamp : Time, id : String) : String
        payload = {
          v:         1,
          scope:     scope,
          timestamp: timestamp.to_rfc3339(fraction_digits: 9),
          id:        id,
        }
        encode_json(payload)
      end

      # Encodes a versioned cursor with surface-specific position fields.
      # The field names are part of the versioned wire contract.
      def self.encode_payload(scope : String, fields : Hash(String, JSON::Any), version : Int32 = 1) : String
        if fields.has_key?("v") || fields.has_key?("scope")
          raise ArgumentError.new("Cursor fields cannot replace the version or scope")
        end
        payload = {
          "v"     => JSON::Any.new(version.to_i64),
          "scope" => JSON::Any.new(scope),
        } of String => JSON::Any
        payload.merge!(fields)
        encode_json(payload)
      end

      def self.decode(raw : String, scope : String) : Cursor
        data = decode_object(raw, scope)
        raise invalid_cursor unless data.size == 4

        raw_timestamp = data["timestamp"]?.try(&.as_s?)
        id = data["id"]?.try(&.as_s?)
        raise invalid_cursor unless raw_timestamp && id
        raise invalid_cursor if id.empty?

        timestamp = Time.parse_rfc3339(raw_timestamp)
        unless timestamp.to_rfc3339(fraction_digits: 9) == raw_timestamp
          raise invalid_cursor
        end
        Cursor.new(timestamp: timestamp, id: id)
      rescue ArgumentError | Base64::Error | JSON::Error | Time::Format::Error
        raise invalid_cursor
      end

      # Decodes a surface-specific cursor and rejects missing or extra fields.
      def self.decode_payload(raw : String, scope : String, fields : Array(String), version : Int32 = 1) : Hash(String, JSON::Any)
        data = decode_object(raw, scope, version)
        raise invalid_cursor unless data.size == fields.size + 2
        fields.each { |field| raise invalid_cursor unless data.has_key?(field) }
        data
      end

      private def self.encode_json(payload : T) : String forall T
        Base64.urlsafe_encode(payload.to_json, padding: false)
      end

      private def self.decode_object(raw : String, scope : String, version : Int32 = 1) : Hash(String, JSON::Any)
        raise invalid_cursor if raw.empty?

        decoded = Base64.decode_string(raw)
        raise invalid_cursor unless Base64.urlsafe_encode(decoded, padding: false) == raw
        data = JSON.parse(decoded).as_h?
        raise invalid_cursor unless data

        actual_version = data["v"]?.try(&.as_i64?)
        cursor_scope = data["scope"]?.try(&.as_s?)
        raise invalid_cursor unless actual_version == version && cursor_scope == scope
        data
      rescue ArgumentError | Base64::Error | JSON::Error
        raise invalid_cursor
      end

      private def self.invalid_cursor : InvalidCursor
        InvalidCursor.new("Invalid keyset cursor")
      end
    end
  end
end
