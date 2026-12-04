# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../error"
require "../rbac"
require "../doctype/definition_store"
require "./read"
require "./uri"

module Facet
  module Document
    # Service answering the inverse of the `links` column: which live
    # documents point at X?
    #
    # `projections.links` carries the canonical `urn:facet:…` URNs a
    # document references (see `doc/backend/links.md`). The `document_links`
    # table mirrors it one row per (target, source) — kept in sync by the
    # `trg_sync_document_links` trigger on `projections` — and serves this
    # query. `target` leads the primary key, so the fan-out first asks which
    # `(domain, doctype)` pairs reference the target, then reads only those
    # referrer rows. A doctype with no referrer is never queried.
    #
    # The candidate pairs intersect the caller's readable doctypes, in the
    # readable enumeration's order. Each pair's list scope is AND-composed
    # exactly as the list endpoints compose it, so a referrer row can never
    # leak past the caller's list visibility. The pairs and their counts
    # stay internal — the response carries only the referrer stub rows.
    #
    # The target read gate runs first: a missing, tombstoned, or denied
    # target is one `NotFound` for a grant holder who cannot see it (the
    # `Document::Read` 404 contract — an inaccessible target is
    # indistinguishable from a missing one) and one `403` for a caller
    # with no read grant on the target doctype at all (the class-level
    # denial `Document::Read` answers with).
    #
    # Match is on the exact URN string: a `?state=`-pinned link is a
    # distinct reference from a link to the live document. A tombstone
    # carries no `document_links` row (the trigger drops the source row's
    # links when `deleted_at` is set); `deleted_at IS NULL` stays in the
    # query as the second guard.
    #
    # Pure read: no mutation, no events. Serves the MCP `get_backrefs` tool
    # and the HTTP `GET|QUERY /Api/:domain/:doctype/:id/backrefs` endpoint.
    module Backrefs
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
        capped : Bool

      # Returns the live documents whose `links` contain the target's URN,
      # stopped at `limit` with `capped` set when the result set reaches it.
      # A failed target gate returns the `Facet::ServiceError` to surface.
      #
      # `references_only` skips referrer doctypes that are sidecars (attached
      # records such as comments) or owned children (`member_of` composition):
      # neither is a cross-reference between independent documents, and each
      # already has its own surface (the sidecar panel, the children section).
      # The "Referenced by" view sets it; the delete warning and the MCP
      # `get_backrefs` tool keep the full list.
      def self.call(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        domain : String,
        doc_type : String,
        doc_id : String,
        limit : Int32 = 100,
        references_only : Bool = false,
      ) : Result | Facet::ServiceError
        # Target gate first — a grant holder that cannot see the target
        # (404) and a caller with no read grant on the doctype at all
        # (403) take their answers from the `Document::Read` contract.
        read_result = Read.call(db, domain, doc_type, doc_id, auth_context)
        return read_result if read_result.is_a?(Facet::ServiceError)

        target_urn = DocURI.from_projection_id(domain, doc_type, doc_id).to_s
        referring = referring_doctypes(db, target_urn)

        items = [] of Item
        RBAC::ReadEnforcer.readable_doctypes(db, auth_context).each do |(ref_domain, ref_doctype)|
          break if items.size >= limit
          next unless referring.includes?({ref_domain, ref_doctype})
          next if references_only && composition_or_sidecar?(db, ref_domain, ref_doctype)
          items.concat(backrefs_of_doctype(db, auth_context, ref_domain, ref_doctype, target_urn, limit - items.size))
        end

        Result.new(items: items, target_urn: target_urn, capped: limit > 0 && items.size >= limit)
      end

      # ── Private ──────────────────────────────────────────────────────────

      # True when the referrer doctype is a sidecar (an attached record such
      # as a comment) or an owned child (`member_of` composition). Neither is
      # a cross-reference between independent documents, so `references_only`
      # skips them. An unknown definition is treated as a plain doctype — the
      # referrer row still passes the list scope and is not hidden here.
      private def self.composition_or_sidecar?(db : DB::Connection, domain : String, doc_type : String) : Bool
        defn = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        return false if defn.nil?
        defn.sidecar || defn.child_doctype?
      end

      # The `(domain, doctype)` pairs that hold at least one live link row
      # for `target_urn`. Drives the fan-out: a pair absent from this set
      # is never queried. Internal — never exposed with counts.
      private def self.referring_doctypes(db : DB::Connection, target_urn : String) : Set({String, String})
        rows = db.query_all(
          "SELECT DISTINCT src_domain, src_doctype FROM document_links WHERE target = $1",
          target_urn,
          as: {String, String},
        )
        rows.to_set
      end

      # Runs the per-doctype backref query. The scope clauses start at
      # placeholder 4 (after the target URN, the source domain, and the
      # source doctype).
      #
      # `projections` stays unaliased: the RBAC scope clauses qualify the
      # outer row as `projections.…` (the child parent-chain clause reads
      # `projections.meta->>'parent_id'`), so an alias here would break a
      # child referrer. `document_links` is aliased `l`; its columns never
      # collide with the unqualified `content` / `meta` / `id` the scope
      # clauses emit.
      private def self.backrefs_of_doctype(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        ref_domain : String,
        ref_doctype : String,
        target_urn : String,
        limit : Int32,
      ) : Array(Item)
        return [] of Item if limit <= 0

        scope_clauses, scope_params = RBAC::ReadEnforcer.list_where_clauses(
          db, ref_domain, ref_doctype, auth_context, start_idx: 4
        )
        where = String.build do |sql|
          sql << "l.target = $1 AND l.src_domain = $2 AND l.src_doctype = $3 AND projections.deleted_at IS NULL"
          scope_clauses.each { |clause| sql << " AND " << clause }
        end
        params = [target_urn, ref_domain, ref_doctype] of ::DB::Any
        params.concat(scope_params)

        rows = db.query_all(
          <<-SQL,
            SELECT projections.id, projections.doc_type, projections.domain, projections.display_name
            FROM document_links l
            JOIN projections
              ON projections.domain = l.src_domain AND projections.doc_type = l.src_doctype AND projections.id = l.src_id
            WHERE #{where}
            ORDER BY l.src_id ASC
            LIMIT #{limit}
          SQL


          args: params,
          as: {String, String, String, String?},
        )
        rows.map do |(id, doc_type, dom, display_name)|
          # Always present — null when the doctype declares no template
          # (same shape as the other stub rows).
          Item.new(id: id, domain: dom, doc_type: doc_type, display_name: display_name)
        end
      end
    end
  end
end
