# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "base64"
require "json"
require "pg"

module Facet
  module AgentTools
    # Keyset pagination for metadata rows stored in `projections`.
    #
    # Every caller supplies the SELECT list and WHERE predicate. The helper
    # adds the `id` keyset predicate, deterministic ordering, and a `limit + 1`
    # probe. The probe is used only for `has_more`; it never reaches the page.
    module MetadataPagination
      DEFAULT_LIMIT = 100
      MAX_LIMIT     = 100

      class Error < Exception
        getter argument : String

        def initialize(@argument : String, message : String)
          super(message)
        end
      end

      record Query,
        sql : String,
        params : Array(::DB::Any),
        limit : Int32,
        cursor : String?

      record Page(T),
        items : Array(T),
        next_cursor : String?,
        has_more : Bool,
        limit : Int32,
        cursor : String?

      # Reads the optional page arguments from a tool argument object.
      def self.limit_arg(args : JSON::Any) : Int32
        raw = args.as_h?.try(&.["limit"]?)
        return DEFAULT_LIMIT if raw.nil? || raw.raw.nil?
        value = raw.as_i64?
        unless value && value >= 1 && value <= MAX_LIMIT
          raise Error.new("limit", "Argument 'limit' must be an integer between 1 and #{MAX_LIMIT}")
        end
        value.to_i32
      end

      def self.cursor_arg(args : JSON::Any) : String?
        raw = args.as_h?.try(&.["cursor"]?)
        return nil if raw.nil? || raw.raw.nil?
        value = raw.as_s?
        if value.nil? || value.empty?
          raise Error.new("cursor", "Argument 'cursor' must be a non-empty string")
        end
        decode_cursor(value)
        value
      end

      # Builds one bounded projection query. `select_sql` and `where_sql` are
      # server-owned fragments; values always travel in `params`.
      def self.build_query(
        select_sql : String,
        where_sql : String,
        params : Array(::DB::Any),
        limit : Int32,
        cursor : String?,
      ) : Query
        unless limit >= 1 && limit <= MAX_LIMIT
          raise Error.new("limit", "Argument 'limit' must be an integer between 1 and #{MAX_LIMIT}")
        end
        after_id = decode_cursor(cursor)
        args = params.dup
        sql = "SELECT #{select_sql} FROM projections WHERE #{where_sql}"
        if after_id
          args << after_id
          sql += " AND id > $#{args.size}"
        end
        args << limit + 1
        sql += " ORDER BY id ASC LIMIT $#{args.size}"
        Query.new(sql: sql, params: args, limit: limit, cursor: cursor)
      end

      # Splits a `limit + 1` result into a page and its continuation signal.
      # `ids` contains the projection id for each item, in the same order.
      def self.page(
        items : Array(T),
        ids : Array(String),
        limit : Int32,
        cursor : String?,
      ) : Page(T) forall T
        raise ArgumentError.new("Metadata page items and ids must have the same size") unless items.size == ids.size
        has_more = items.size > limit
        page_items = has_more ? items.first(limit) : items
        page_ids = has_more ? ids.first(limit) : ids
        next_cursor = has_more && !page_ids.empty? ? encode_cursor(page_ids.last) : nil
        Page(T).new(
          items: page_items,
          next_cursor: next_cursor,
          has_more: has_more,
          limit: limit,
          cursor: cursor,
        )
      end

      # JSON fields shared by every metadata tool payload.
      def self.pagination_fields(page : Page(T)) : Hash(String, JSON::Any) forall T
        {
          "limit"       => JSON::Any.new(page.limit.to_i64),
          "cursor"      => JSON::Any.new(page.cursor),
          "next_cursor" => JSON::Any.new(page.next_cursor),
          "has_more"    => JSON::Any.new(page.has_more),
        }
      end

      private def self.encode_cursor(id : String) : String
        Base64.urlsafe_encode({v: 1, id: id}.to_json, padding: false)
      end

      private def self.decode_cursor(raw : String?) : String?
        return nil if raw.nil?
        raise Error.new("cursor", "Invalid metadata cursor") if raw.empty?

        decoded = begin
          Base64.decode_string(raw)
        rescue ArgumentError
          raise Error.new("cursor", "Invalid metadata cursor")
        end
        data = begin
          JSON.parse(decoded).as_h?
        rescue JSON::Error
          nil
        end
        raise Error.new("cursor", "Invalid metadata cursor") unless data

        version = data["v"]?.try(&.as_i64?)
        id = data["id"]?.try(&.as_s?)
        if version.nil? || id.nil?
          raise Error.new("cursor", "Invalid metadata cursor")
        end
        if version != 1 || id.empty? || data.size != 2
          raise Error.new("cursor", "Invalid metadata cursor")
        end
        id
      end
    end
  end
end
