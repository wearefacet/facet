# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "../error"
require "../rbac"
require "../util/keyset_cursor"
require "./access"
require "./store"

module Facet
  module Artifact
    # "Where is this artifact used?" — the read side of `artifact_references`.
    # The artifact gate runs first. Every returned row also passes its own
    # doctype's list scope. Pair order is `(domain, doc_type)`; row order is
    # `last_reference_at DESC, id ASC`, with `resource_field ASC` breaking
    # exact ties between placements of one document.
    #
    # Pure read: no mutation, no events. Serves the MCP `list_artifact_refs`
    # tool. The operator surface remains `Artifact::Admin.references`.
    module Refs
      PAIR_PAGE_SIZE = 128

      # One referencing document with its placement detail.
      record Item,
        id : String,
        domain : String,
        doc_type : String,
        display_name : String?,
        field : String,
        last_reference_at : Time

      record Result,
        items : Array(Item),
        capped : Bool,
        next_cursor : String? = nil

      private record Position,
        domain : String,
        doc_type : String,
        timestamp : Time,
        id : String,
        field : String

      # Returns one readable page. `capped` keeps its existing meaning: the
      # returned page reached `limit`. `next_cursor` is present only when the
      # `limit + 1` readable-row probe found another row.
      def self.call(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        artifact_id : String,
        limit : Int32 = 100,
        cursor : String? = nil,
      ) : Result | Facet::ServiceError
        # Unknown, tombstoned, ownerless, and denied artifacts collapse into
        # one non-disclosing NotFound before cursor or referrer processing.
        artifact = Store.find_artifact(db, artifact_id)
        return error(404, "Artifact not found") unless artifact
        return error(404, "Artifact not found (deleted)") if artifact.deleted_at
        return error(404, "Artifact not found") unless Access.can_read?(db, auth_context, artifact_id)

        scope = "artifact-refs:#{artifact_id}"
        position = parse_cursor(cursor, scope)
        items = [] of Item
        return Result.new(items: items, capped: false) if limit <= 0

        each_reference_pair(db, artifact_id, position.try(&.domain), position.try(&.doc_type)) do |domain, doc_type|
          after = position if position && position.domain == domain && position.doc_type == doc_type
          items.concat(readable_refs_of_pair(
            db, auth_context, artifact_id, domain, doc_type,
            limit - items.size + 1, after
          ))
          items.size <= limit
        end

        has_more = items.size > limit
        items = items.first(limit) if has_more
        next_cursor = next_cursor(items.last?, scope) if has_more
        Result.new(items: items, capped: items.size >= limit, next_cursor: next_cursor)
      rescue Util::KeysetCursor::InvalidCursor
        error(422, "Invalid cursor")
      end

      # ── Internals ─────────────────────────────────────────────────────────

      private def self.error(status : Int32, message : String) : Facet::ServiceError
        Facet::ServiceError.new(status, message)
      end

      private def self.parse_cursor(raw : String?, scope : String) : Position?
        return nil if raw.nil?
        data = Util::KeysetCursor.decode_payload(
          raw, scope, ["domain", "doc_type", "timestamp", "id", "field"]
        )
        domain = data["domain"].as_s?
        doc_type = data["doc_type"].as_s?
        raw_timestamp = data["timestamp"].as_s?
        id = data["id"].as_s?
        field = data["field"].as_s?
        unless domain && doc_type && raw_timestamp && id && field
          raise Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
        end
        unless present_position_strings?(domain, doc_type, id, field)
          raise Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
        end

        timestamp = Time.parse_rfc3339(raw_timestamp)
        unless timestamp.to_rfc3339(fraction_digits: 9) == raw_timestamp
          raise Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
        end
        Position.new(domain: domain, doc_type: doc_type, timestamp: timestamp, id: id, field: field)
      rescue ArgumentError | Time::Format::Error | IndexError
        raise Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
      end

      private def self.present_position_strings?(domain : String, doc_type : String, id : String, field : String) : Bool
        !domain.empty? && !doc_type.empty? && !id.empty? && !field.empty?
      end

      private def self.next_cursor(item : Item?, scope : String) : String?
        return nil unless item
        Util::KeysetCursor.encode_payload(scope, {
          "domain"    => JSON::Any.new(item.domain),
          "doc_type"  => JSON::Any.new(item.doc_type),
          "timestamp" => JSON::Any.new(item.last_reference_at.to_rfc3339(fraction_digits: 9)),
          "id"        => JSON::Any.new(item.id),
          "field"     => JSON::Any.new(item.field),
        })
      end

      # Walks distinct `(domain, doc_type)` pairs in order. The optional start
      # pair is inclusive so the first batch can resume inside that pair.
      # Each page is closed before the block runs so per-pair RBAC queries can
      # use the same connection.
      private def self.each_reference_pair(
        db : DB::Connection,
        artifact_id : String,
        start_domain : String? = nil,
        start_doc_type : String? = nil,
        & : String, String -> Bool
      ) : Nil
        after_domain = start_domain
        after_doc_type = start_doc_type
        inclusive = !start_domain.nil?

        loop do
          pairs = reference_pair_page(db, artifact_id, after_domain, after_doc_type, inclusive)
          break if pairs.empty?

          pairs.each do |(domain, doc_type)|
            return unless yield domain, doc_type
          end

          last = pairs.last
          after_domain = last[0]
          after_doc_type = last[1]
          inclusive = false
          break if pairs.size < PAIR_PAGE_SIZE
        end
      end

      # Distinct `(domain, doc_type)` pairs among the artifact's referrers.
      # `artifact_references` carries no `doc_type` — resolve it from the
      # referrer's projection, newest row first.
      private def self.reference_pair_page(
        db : DB::Connection,
        artifact_id : String,
        after_domain : String?,
        after_doc_type : String?,
        inclusive : Bool,
      ) : Array({String, String})
        clause = ""
        if after_domain && after_doc_type
          operator = inclusive ? ">=" : ">"
          clause = "AND (r.domain > $2 OR (r.domain = $2 AND p.doc_type #{operator} $3))"
        end
        sql = <<-SQL
          SELECT DISTINCT r.domain, p.doc_type
          FROM artifact_references r
          JOIN LATERAL (
            SELECT doc_type
            FROM projections
            WHERE domain = r.domain AND id = r.resource_id
            ORDER BY updated_at DESC
            LIMIT 1
          ) p ON true
          WHERE r.artifact_id = $1 AND p.doc_type IS NOT NULL
          #{clause}
          ORDER BY 1, 2
          LIMIT #{PAIR_PAGE_SIZE}
        SQL

        if after_domain && after_doc_type
          db.query_all(sql, artifact_id, after_domain, after_doc_type, as: {String, String})
        else
          db.query_all(sql, artifact_id, as: {String, String})
        end
      end

      # Readable reference rows for one `(domain, doc_type)` pair. The caller
      # asks for one extra row to probe continuation after RBAC filtering.
      private def self.readable_refs_of_pair(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        artifact_id : String,
        domain : String,
        doc_type : String,
        limit : Int32,
        after : Position?,
      ) : Array(Item)
        return [] of Item if limit <= 0
        return [] of Item if RBAC::ReadEnforcer.read_denied?(domain, doc_type, auth_context)

        params = [artifact_id, domain, doc_type] of ::DB::Any
        where = String.build do |sql|
          sql << "p.domain = $2 AND p.doc_type = $3 AND p.deleted_at IS NULL"
          sql << " AND p.id IN (SELECT resource_id FROM artifact_references"
          sql << " WHERE artifact_id = $1 AND domain = $2)"
          if after
            params << after.timestamp
            timestamp_idx = params.size
            params << after.id
            id_idx = params.size
            params << after.field
            field_idx = params.size
            sql << " AND (ref.last_reference_at < $#{timestamp_idx}"
            sql << " OR (ref.last_reference_at = $#{timestamp_idx} AND p.id > $#{id_idx})"
            sql << " OR (ref.last_reference_at = $#{timestamp_idx} AND p.id = $#{id_idx}"
            sql << " AND ref.resource_field > $#{field_idx}))"
          end
        end
        scope_clauses, scope_params = RBAC::ReadEnforcer.list_where_clauses(
          db, domain, doc_type, auth_context, start_idx: params.size + 1)
        scope_clauses.each { |clause| where += " AND #{clause}" }
        params.concat(scope_params)

        rows = db.query_all(
          <<-SQL,
            SELECT p.id, p.display_name, ref.resource_field, ref.last_reference_at
            FROM projections p
            JOIN LATERAL (
              SELECT resource_field, last_reference_at
              FROM artifact_references
              WHERE artifact_id = $1 AND domain = $2 AND resource_id = p.id
            ) ref ON true
            WHERE #{where}
            ORDER BY ref.last_reference_at DESC, p.id ASC, ref.resource_field ASC
            LIMIT #{limit}
          SQL


          args: params,
          as: {String, String?, String, Time},
        )
        rows.map do |(id, display_name, field, last_reference_at)|
          Item.new(
            id: id, domain: domain, doc_type: doc_type,
            display_name: display_name, field: field,
            last_reference_at: last_reference_at,
          )
        end
      end
    end
  end
end
