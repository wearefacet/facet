# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../error"
require "../rbac"
require "../doctype/definition_store"
require "../util/keyset_cursor"
require "./read"
require "./uri"

module Facet
  module Document
    # Service answering the inverse of the `links` column: which live
    # documents point at X?
    #
    # `document_links` drives a bounded scan of referring `(domain, doctype)`
    # pairs. Rows follow `(domain, doctype, src_id)` order. Each pair uses the
    # same list scope as the list endpoints, so a referrer never leaks past
    # the caller's visibility. The target read gate runs before the pair scan.
    #
    # Match is on the exact URN string. A `?state=`-pinned link is distinct
    # from a link to the live document. Tombstoned referrers are excluded.
    #
    # Pure read: no mutation, no events. Serves the MCP `get_backrefs` tool
    # and the HTTP `GET|QUERY /Api/:domain/:doctype/:id/backrefs` endpoint.
    module Backrefs
      PAIR_PAGE_SIZE = 128

      # Internal batch seam for focused boundary specs.
      class_property pair_batch_size : Int32 = PAIR_PAGE_SIZE

      # One referring document, in the stub-row shape the relation surfaces
      # already consume.
      record Item,
        id : String,
        domain : String,
        doc_type : String,
        display_name : String?

      record Result,
        items : Array(Item),
        target_urn : String,
        capped : Bool,
        next_cursor : String? = nil

      private record Position,
        domain : String,
        doc_type : String,
        id : String

      # Returns one readable page. `capped` keeps its existing meaning: the
      # returned page reached `limit`. `next_cursor` is present only when the
      # `limit + 1` probe found another readable row.
      #
      # `references_only` skips sidecars and owned children. The target gate
      # keeps the `Document::Read` 403/404 contract.
      def self.call(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        domain : String,
        doc_type : String,
        doc_id : String,
        limit : Int32 = 100,
        references_only : Bool = false,
        cursor : String? = nil,
      ) : Result | Facet::ServiceError
        read_result = Read.call(db, domain, doc_type, doc_id, auth_context)
        return read_result if read_result.is_a?(Facet::ServiceError)

        target_urn = DocURI.from_projection_id(domain, doc_type, doc_id).to_s
        scope = cursor_scope(target_urn, references_only)
        position = parse_cursor(cursor, scope)
        items = [] of Item
        return Result.new(items: items, target_urn: target_urn, capped: false) if limit <= 0

        start_domain = position.try(&.domain)
        start_doc_type = position.try(&.doc_type)
        each_referring_pair(db, target_urn, start_domain, start_doc_type) do |ref_domain, ref_doctype|
          if readable_pair?(auth_context, ref_domain, ref_doctype) &&
             !(references_only && composition_or_sidecar?(db, ref_domain, ref_doctype))
            after_id = position if position && position.domain == ref_domain && position.doc_type == ref_doctype
            items.concat(backrefs_of_doctype(
              db, auth_context, ref_domain, ref_doctype, target_urn,
              limit - items.size + 1, after_id.try(&.id)
            ))
          end
          items.size <= limit
        end

        has_more = items.size > limit
        items = items.first(limit) if has_more
        next_cursor = next_cursor(items.last?, scope) if has_more
        Result.new(
          items: items,
          target_urn: target_urn,
          capped: items.size >= limit,
          next_cursor: next_cursor,
        )
      rescue Util::KeysetCursor::InvalidCursor
        Facet::ServiceError.new(422, "Invalid cursor")
      end

      # ── Private ──────────────────────────────────────────────────────────

      private def self.cursor_scope(target_urn : String, references_only : Bool) : String
        "document-backrefs:#{target_urn}:#{references_only}"
      end

      private def self.parse_cursor(raw : String?, scope : String) : Position?
        return nil if raw.nil?
        data = Util::KeysetCursor.decode_payload(raw, scope, ["domain", "doc_type", "id"])
        domain = data["domain"].as_s?
        doc_type = data["doc_type"].as_s?
        id = data["id"].as_s?
        unless domain && doc_type && id
          raise Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
        end
        if domain.empty? || doc_type.empty? || id.empty?
          raise Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
        end
        Position.new(domain: domain, doc_type: doc_type, id: id)
      end

      private def self.next_cursor(item : Item?, scope : String) : String?
        return nil unless item
        Util::KeysetCursor.encode_payload(scope, {
          "domain"   => JSON::Any.new(item.domain),
          "doc_type" => JSON::Any.new(item.doc_type),
          "id"       => JSON::Any.new(item.id),
        })
      end

      private def self.readable_pair?(auth_context : RBAC::AuthContext, domain : String, doc_type : String) : Bool
        return false if auth_context.preview? && domain != auth_context.preview_domain
        !RBAC::ReadEnforcer.read_denied?(domain, doc_type, auth_context)
      end

      # True when the referrer doctype is a sidecar or an owned child.
      private def self.composition_or_sidecar?(db : DB::Connection, domain : String, doc_type : String) : Bool
        defn = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        return false if defn.nil?
        defn.sidecar || defn.child_doctype?
      end

      # Walks distinct referring pairs in keyset batches. The optional start
      # pair is inclusive so the first page can resume inside that pair.
      private def self.each_referring_pair(
        db : DB::Connection,
        target_urn : String,
        start_domain : String? = nil,
        start_doc_type : String? = nil,
        & : String, String -> Bool
      ) : Nil
        after_domain = start_domain
        after_doc_type = start_doc_type
        inclusive = !start_domain.nil?

        loop do
          pairs = referring_pair_page(db, target_urn, after_domain, after_doc_type, inclusive)
          break if pairs.empty?

          pairs.each do |(domain, doc_type)|
            return unless yield domain, doc_type
          end

          last = pairs.last
          after_domain = last[0]
          after_doc_type = last[1]
          inclusive = false
          break if pairs.size < pair_batch_size
        end
      end

      private def self.referring_pair_page(
        db : DB::Connection,
        target_urn : String,
        after_domain : String?,
        after_doc_type : String?,
        inclusive : Bool,
      ) : Array({String, String})
        clause = ""
        if after_domain && after_doc_type
          operator = inclusive ? ">=" : ">"
          clause = "AND (src_domain > $2 OR (src_domain = $2 AND src_doctype #{operator} $3))"
        end
        sql = <<-SQL
          SELECT DISTINCT src_domain, src_doctype
          FROM document_links
          WHERE target = $1
          #{clause}
          ORDER BY 1, 2
          LIMIT #{pair_batch_size}
        SQL

        if after_domain && after_doc_type
          db.query_all(sql, target_urn, after_domain, after_doc_type, as: {String, String})
        else
          db.query_all(sql, target_urn, as: {String, String})
        end
      end

      # Reads one pair with the caller's list scope and an optional src_id
      # position. The caller asks for one extra row to probe continuation.
      private def self.backrefs_of_doctype(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        ref_domain : String,
        ref_doctype : String,
        target_urn : String,
        limit : Int32,
        after_id : String?,
      ) : Array(Item)
        return [] of Item if limit <= 0

        params = [target_urn, ref_domain, ref_doctype] of ::DB::Any
        where = String.build do |sql|
          sql << "l.target = $1 AND l.src_domain = $2 AND l.src_doctype = $3 AND projections.deleted_at IS NULL"
          if after_id
            params << after_id
            sql << " AND l.src_id > $#{params.size}"
          end
        end
        scope_clauses, scope_params = RBAC::ReadEnforcer.list_where_clauses(
          db, ref_domain, ref_doctype, auth_context, start_idx: params.size + 1
        )
        scope_clauses.each { |clause| where += " AND #{clause}" }
        params.concat(scope_params)

        rows = db.query_all(
          <<-SQL,
            SELECT projections.id, projections.doc_type, projections.domain, projections.display_name
            FROM document_links l
            JOIN projections
              ON projections.domain = l.src_domain AND projections.doc_type = l.src_doctype AND projections.id = l.src_id
            WHERE #{where}
            ORDER BY l.src_domain ASC, l.src_doctype ASC, l.src_id ASC
            LIMIT #{limit}
          SQL


          args: params,
          as: {String, String, String, String?},
        )
        rows.map do |(id, doc_type, dom, display_name)|
          Item.new(id: id, domain: dom, doc_type: doc_type, display_name: display_name)
        end
      end
    end
  end
end
