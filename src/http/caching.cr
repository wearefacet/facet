# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "digest/sha256"
require "json"
require "db"
require "./list_request"
require "../rbac"
require "../doctype/definition_store"
require "../document/collection_version"

module Facet
  module HTTP
    # ── HTTP caching (ETag) ───────────────────────────────────────────
    #
    # Two flavors of validators are emitted:
    #
    # - **Single-document reads** (`GET /Api/:domain/:doctype/:id` and
    #   nested child reads under `/Api/:domain/:doctype/:id/:rel/...`):
    #   the ETag is `document_tag` — the projection's `state` (the ULID
    #   of the last mutation applied), the doctype definition row's
    #   `state`, and the caller's effective authorization fingerprint,
    #   joined by `:`. It strictly identifies the served content: any
    #   mutation produces a new `state`, so a stale client
    #   `If-None-Match` never yields a phantom 304; the definition
    #   component rotates every document's validator when the definition
    #   row is re-touched (a derived-column back-fill, `Doctype::Reproject`,
    #   changes `meta.display_name` without touching the document); and
    #   the authorization component rotates the validator when permissions,
    #   visible tags, or app grants change, so a revoked or narrowed caller
    #   cannot receive a cached 304. A `select` read adds a canonical digest
    #   of the selected field set, so a full response and a subset response
    #   cannot receive each other's 304. The top-level route emits it inline;
    #   nested child reads inherit it from the `Document::Read::Result`
    #   branch of `write_result`.
    #
    # - **Collection reads** (top-level `GET /Api/:domain/:doctype`,
    #   nested child lists `GET .../:id/:rel`, and sidecar lists
    #   `GET .../:id/:sidecar`): the ETag is composed of four parts
    #   joined by `:`:
    #     `<role_fingerprint>:<scope_fingerprint>:<request_digest>:<version_tag>`
    #   where `version_tag` is the `GREATEST` of the definition row's
    #   `updated_at` and `max(updated_at)` over the rows that back the
    #   listing (live + tombstoned — so deletes bump it), scoped to the
    #   whole doctype at the top level, to one parent's children on a
    #   child list, and to one host's sidecars on a sidecar list. The
    #   definition row participates for the same reason the single-document
    #   validator carries the definition `state`: a reproject run touches
    #   the definition row once, and every collection cache of the
    #   doctype revalidates. The role fingerprint carries the effective
    #   authorization policy digest (permissions, visible tags, app grant),
    #   and the scope fingerprint carries the *live resolved* scope inputs
    #   (the caller's organizational unit and the domain's resolved context
    #   sets, including `$domain_editor`'s `editor_domains`), so neither a
    #   policy change nor a live scope-input change (same `max(updated_at)`)
    #   can serve a stale body. The request digest ensures different request
    #   parameters do not coalesce. On a child list the only caller-supplied
    #   parameter is `aggregate` (page/items/sort/filters are fixed), so the
    #   digest is built from a minimal `ListRequest` carrying just that
    #   value; on a sidecar list every parameter is fixed by the path, so
    #   the digest slot holds the constant marker `sidecar`. Because the
    #   heavy items query is short-circuited on a 304, collection routes need
    #   not run the items query at all on cache hits — the only DB cost on a
    #   hit is the O(log n) `max(updated_at)` lookup, one primary-key read of
    #   the definition row, and (for a real principal) the live scope-input
    #   resolution. Every 304 must follow authorization: `*` matches
    #   unconditionally, so an unauthorized caller must never reach the
    #   short-circuit.
    module Caching
      extend self

      # Cache policy for every response that carries a document or collection
      # validator. The body depends on the caller's effective authorization
      # (role permissions, visible tags, app grant), so shared caches must
      # not store it and browsers must not reuse it without revalidation.
      PRIVATE_NO_STORE = "private, no-store"

      # Sets the response `ETag` header. Quotes the tag per RFC 7232. Also
      # stamps the response with the private, no-store cache policy so a
      # revocation cannot leave a reusable body in a shared or browser cache.
      def set_etag_header(env, tag : String) : Nil
        env.response.headers["ETag"] = "\"#{tag}\""
        env.response.headers["Cache-Control"] = PRIVATE_NO_STORE
      end

      # Builds the single-document validator: the projection `state`, the
      # doctype definition row's `state`, the caller's effective authorization
      # fingerprint, and (when present) a canonical digest of the `select`
      # fields. The definition component lets a derived-column back-fill
      # rotate every document's validator with one definition-row touch. The
      # authorization component rotates the validator when permissions,
      # visible tags, or app grants change, so a revoked or narrowed caller
      # never receives a cached 304. The select component keeps a full response
      # and a subset response distinct; its canonical form ignores order and
      # duplicates. A nil definition state (definition row missing) degrades
      # to the bare document state, still joined with the authorization
      # fingerprint.
      def document_tag(
        state : String,
        definition_state : String?,
        auth_context : Facet::RBAC::AuthContext,
        select_fields : Array(String)? = nil,
      ) : String
        base = definition_state ? "#{state}:#{definition_state}" : state
        tag = "#{base}:#{role_fingerprint(auth_context)}"
        return tag if select_fields.nil?

        "#{tag}:select:#{select_fingerprint(select_fields)}"
      end

      # Canonical digest of a selected field set. Sorted and deduplicated so
      # equivalent selections share one validator, and hashed so arbitrary
      # field names never enter the ETag header.
      private def select_fingerprint(select_fields : Array(String)) : String
        canonical = JSON.build do |json|
          json.array do
            select_fields.uniq.sort!.each { |field| json.string(field) }
          end
        end
        Digest::SHA256.hexdigest(canonical)[0, 16]
      end

      # The single-document validator for a write response — the same
      # composed tag the next GET of the document emits, so a client that
      # stores the write's ETag gets a 304 on its next read. A nil `db`
      # (a caller without a presentation connection) opens a read-only one:
      # one pooled checkout for one indexed row, the same cost
      # `present_content` already pays on the nil path. A missing
      # definition row degrades to the bare `state` (joined with the
      # authorization fingerprint), which still never yields a phantom 304
      # — it only misses one revalidation.
      def write_document_tag(
        db : DB::Connection?,
        projection : Facet::Mutation::Client::Projection,
        auth_context : Facet::RBAC::AuthContext,
      ) : String
        doctype_id = "#{projection.domain}.#{projection.doc_type}"
        definition_state = if db
                             Facet::Doctype::DefinitionStore.fetch_state(db, doctype_id)
                           else
                             Database.with_db(:read_only) { |ro| Facet::Doctype::DefinitionStore.fetch_state(ro, doctype_id) }
                           end
        document_tag(projection.state, definition_state, auth_context)
      end

      # Sets the `X-Facet-LSN` response header from the fiber's commit WAL
      # position, when one was captured (a write on an entry with a read
      # replica). No header otherwise. The client echoes it back as
      # `X-Facet-Min-LSN` on later reads so they never observe a replica
      # that has not replayed this write.
      def write_commit_lsn_header(env) : Nil
        if lsn = Fiber.current.commit_lsn
          env.response.headers["X-Facet-LSN"] = lsn.to_s
        end
      end

      # Returns true when the request's `If-None-Match` header matches `tag`.
      # Handles `*`, quoted validators, and the weak `W/"..."` prefix
      # (weak ETags are treated as equivalent to strong for the purposes of
      # `If-None-Match`, since we only emit strong validators and any match
      # means a fresh-enough resource for a GET).
      #
      # Callers MUST authorize the request before calling this: `*` matches
      # unconditionally, so an unauthorized caller must never reach a 304.
      def not_modified?(env, tag : String) : Bool
        header = env.request.headers["If-None-Match"]?
        return false if header.nil? || header.empty?

        candidates = header.split(',').map(&.strip)
        return true if candidates.includes?("*")

        quoted = "\"#{tag}\""
        candidates.any? do |c|
          # Strip the weak prefix `W/` and compare the quoted validator.
          c.lchop("W/") == quoted
        end
      end

      # Writes a 304 Not Modified response (no body). The `ETag` header and
      # the private, no-store cache policy are also set so the client sees
      # the validator that produced the 304.
      def write_not_modified(env, tag : String) : Nil
        set_etag_header(env, tag)
        env.response.status_code = 304
      end

      # Builds a stable role fingerprint for inclusion in collection ETags.
      #
      # The role fingerprint prevents a stale collection body from being
      # served with a 304 after the *same* `max(state)` but a different
      # user/role — e.g. an admin's cached listing must not be served to a
      # scoped user, and a role whose permissions, visible tags, or app
      # grant changed must not get its old listing back even if no document
      # mutated and the role id stayed the same. The real-principal form
      # carries a canonical digest of the effective authorization.
      #
      # The preview principal carries no `ActiveRole` — the capability is
      # bound to one draft domain — so the fingerprint is the account and
      # the draft domain, under a distinct `preview:` prefix. The prefix
      # also keeps a preview tag from matching a real principal's
      # `<account_id>:<role_id>:<auth_digest>` tag.
      def role_fingerprint(auth_context : Facet::RBAC::AuthContext) : String
        case principal = auth_context.principal
        when Facet::RBAC::Principal::System
          "system:#{principal.account_id}"
        when Facet::RBAC::Principal::Preview
          "preview:#{principal.account_id}:#{principal.preview_domain}"
        when Facet::RBAC::Principal::Real
          "#{principal.account_id}:#{principal.active_role.role_id}:#{authorization_digest(auth_context)}"
        else
          # The Principal hierarchy is closed (see src/rbac/principal.cr).
          # A new variant must extend this method — fail loud with the
          # variant name, not with a confusing cast error.
          raise "role_fingerprint: unhandled principal variant #{principal.class.name}"
        end
      end

      # Stable digest of the effective authorization a real principal carries:
      # visible tag map, permission set, app id, and app-grant ceiling.
      # Canonicalized (sorted keys/entries/actions) so equivalent policies
      # hash equally and any policy change rotates the validator.
      private def authorization_digest(auth_context : Facet::RBAC::AuthContext) : String
        Digest::SHA256.hexdigest(canonical_authorization(auth_context))[0, 16]
      end

      private def canonical_authorization(auth_context : Facet::RBAC::AuthContext) : String
        principal = auth_context.principal
        role = principal.is_a?(Facet::RBAC::Principal::Real) ? principal.active_role : nil
        return "" unless role

        JSON.build do |json|
          json.object do
            json.field "visible_tags", canonical_visible_tags(role.visible_tags)
            json.field "permissions", canonical_permissions(role.permissions)
            json.field "app_id", auth_context.app_id || ""
            json.field "app_grant", canonical_effective_scope(auth_context.app_grant)
          end
        end
      end

      private def canonical_visible_tags(visible_tags : Facet::RBAC::VisibleTags) : String
        entries = visible_tags.to_h.to_a.sort_by(&.[0]).map do |key, tags|
          JSON.build do |json|
            json.object do
              json.field "key", key
              json.field "tags" do
                json.array do
                  tags.sort.each { |tag| json.string(tag) }
                end
              end
            end
          end
        end
        "[#{entries.join(",")}]"
      end

      private def canonical_permissions(permissions : Array(Facet::RBAC::Permission)) : String
        entries = permissions.map { |permission| canonical_permission(permission) }.sort!
        "[#{entries.join(",")}]"
      end

      private def canonical_permission(permission : Facet::RBAC::Permission) : String
        JSON.build do |json|
          json.object do
            json.field "action", permission.action
            json.field "domain", permission.domain
            json.field "path" do
              json.array { permission.path.each { |segment| json.string(segment) } }
            end
            json.field "scope" do
              json.array { permission.scope.sort.each { |scope| json.string(scope) } }
            end
            json.field "except" do
              json.array { permission.except_paths.sort.each { |entry| json.string(entry) } }
            end
          end
        end
      end

      private def canonical_effective_scope(scope : Facet::RBAC::EffectiveScope?) : String
        return "none" unless scope

        entries = scope.entries.map do |entry|
          JSON.build do |json|
            json.object do
              json.field "target", entry.target
              json.field "domain", entry.domain
              json.field "path" do
                json.array { entry.path.each { |segment| json.string(segment) } }
              end
              json.field "actions" do
                json.array { entry.actions.to_a.sort.each { |action| json.string(action) } }
              end
              json.field "permissions", canonical_permissions(entry.permissions)
            end
          end
        end
        "[#{entries.sort.join(",")}]"
      end

      # Stable digest of the live scope inputs a collection listing depends
      # on: the caller's resolved `ScopeContext` (account id and
      # organizational unit) and every context set resolved for `domain`
      # (e.g. `editor_domains`, which backs `$domain_editor`). These inputs
      # can change readable rows without changing the role policy or the
      # doctype version, so they belong in the collection validator. Returns
      # `"none"` for system and preview principals, which evaluate no named
      # scope.
      def scope_fingerprint(
        db : DB::Connection,
        auth_context : Facet::RBAC::AuthContext,
        domain : String,
      ) : String
        return "none" unless auth_context.principal.is_a?(Facet::RBAC::Principal::Real)

        scope_context = Facet::RBAC::ScopeContext.load(db, auth_context.account_id)
        context_results = Facet::RBAC::ContextResolver.resolve_for_domain(db, domain, scope_context)
        Digest::SHA256.hexdigest(canonical_scope_inputs(scope_context, context_results))[0, 16]
      end

      private def canonical_scope_inputs(
        scope_context : Facet::RBAC::ScopeContext,
        context_results : Hash(String, Array(String)),
      ) : String
        JSON.build do |json|
          json.object do
            json.field "account_id", scope_context.account_id
            json.field "organizational_unit", scope_context.organizational_unit
            json.field "context_sets" do
              json.object do
                context_results.keys.sort!.each do |name|
                  json.field name do
                    json.array do
                      context_results[name].sort.each { |value| json.string(value) }
                    end
                  end
                end
              end
            end
          end
        end
      end

      # Stable digest of the authorization state that scopes one document
      # export artifact. It combines the effective role policy (permissions,
      # visible tags, app grant — the same `role_fingerprint` collection
      # caching uses), the live resolved scope inputs (account organizational
      # unit and domain context sets — the same `scope_fingerprint`), the
      # doctype definition state (field sensitivity tags and named scope
      # definitions), and the source/ancestor collection version (row
      # mutation state). The export job stores this digest in its result;
      # the download route recomputes it and answers `404` when it changed,
      # so a narrowed row scope, visible tag change, or a source/ancestor row
      # mutation that removes rows from the caller's read reach cannot serve
      # an old file.
      def export_artifact_fingerprint(
        db : DB::Connection,
        auth_context : Facet::RBAC::AuthContext,
        domain : String,
        doc_type : String,
      ) : String
        definition_state = Facet::Doctype::DefinitionStore.fetch_state(db, "#{domain}.#{doc_type}") || "none"
        source_version = Facet::Document::CollectionVersion.collection_version(db, domain, doc_type)
          .try(&.to_rfc3339(fraction_digits: 6)) || "none"
        Digest::SHA256.hexdigest([
          role_fingerprint(auth_context),
          scope_fingerprint(db, auth_context, domain),
          definition_state,
          source_version,
        ].join(":"))[0, 16]
      end

      # Canonical SHA-256 digest (hex, first 16 chars) of a `ListRequest`.
      #
      # The list endpoint accepts parameters via JSON body, query string, or
      # a merge of both — so a URL-based fingerprint is insufficient. This
      # delegates the canonical serialization to `ListRequest#to_json` (which
      # sorts filter keys for stable output) and hashes the result. Two
      # requests with the same effective `ListRequest` collapse to the same
      # digest regardless of transport.
      def list_request_fingerprint(list_req : HTTP::ListRequest) : String
        Digest::SHA256.hexdigest(list_req.to_json)[0, 16]
      end
    end
  end
end
