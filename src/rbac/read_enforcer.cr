# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "../util/identifier"
require "../util/qualified_ref"
require "./scope_context"
require "./scope_predicate"
require "./metadata_preload"
require "./enforcer_support"

module Facet
  module RBAC
    # Enforces RBAC on read operations (single document and list).
    #
    # Permission scopes reference named scopes declared on the target
    # doctype. At enforcement time, the alias is expanded against the
    # doctype definition into a `field -> ScopeValue` `where` map, then:
    #
    # - For single-doc read: fetch-then-check (we need the content).
    # - For list: compile the expanded `where` into SQL (never fetch-all-then-filter).
    # - Apply field-level read mask on serialization.
    module ReadEnforcer
      DOCTYPE_BATCH_SIZE     =  100
      MAX_DOCTYPE_BATCH_SIZE = 1000

      record DoctypeRow,
        id : String,
        domain : String?

      # Checks whether the caller may read a single document.
      #
      # Returns `true` if authorized, `false` for non-disclosing not-found.
      # `authorize_path` overrides the doctype path the gate checks — see
      # `WriteEnforcer.authorize_create` for the nested-route contract. The
      # row-level scope evaluation stays leaf-based (`doc_type`).
      #
      # `authorize_root_id` is the `core.DocType` row id a nested route
      # descends from. When the path targets a definition-plane child
      # (`CollectionView` / `DocumentView`), a reader of the described doctype
      # reads the configuration row too — the nested twin of B-86.
      # `include_deleted` relaxes only the row-state predicate for the
      # tombstone visibility fallback. Relation and scope rules still apply.
      # `expected_state` binds the row gate to one projection version; a
      # mismatched version answers `false`.
      def self.authorized?(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : AuthContext,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
        *,
        include_deleted : Bool = false,
        expected_state : String? = nil,
      ) : Bool
        return PreviewEnforcer.authorizes?(db, "read", domain, doc_type, doc_id, auth_context) if auth_context.preview?

        # Definition-plane children of a readable doctype (B-86 on the nested
        # route): the configuration belongs to the doctype, so reading the
        # doctype reads every row of it.
        return true if definition_child_readable?(domain, auth_context, authorize_path, authorize_root_id)

        # Structural metadata (B-86, B-123): the metadata gate is a union
        # with the generic gate, so a scoped read line on the metadata
        # doctype can never remove a row the caller's grants reach. A Denied
        # gate — no read line on the metadata doctype at all — serves the
        # rows the grants reach (flat gate only).
        metadata = authorize_path.nil? && MetadataGate.metadata_doctype?(domain, doc_type)
        # App-scoped caller: the metadata plane answers solely from the
        # effective scope (`MetadataGate`). The role-line branches below
        # would widen the answer past the grant.
        return MetadataGate.row_readable?(doc_type, doc_id, auth_context) if metadata && auth_context.app_scoped?
        if metadata &&
           EnforcerSupport.dispatch_action("read", domain, doc_type, auth_context, authorize_path).denied?
          return MetadataGate.row_readable?(doc_type, doc_id, auth_context)
        end

        result = EnforcerSupport.row_authorized?(db, "read", domain, doc_type, doc_id, auth_context, authorize_path, include_deleted: include_deleted, expected_state: expected_state)

        # Monotonic union (B-123): a scoped read line whose row scope fails
        # still serves the row when the metadata gate reaches it.
        return MetadataGate.row_readable?(doc_type, doc_id, auth_context) if metadata && !result

        result
      end

      # Checks whether the caller may read a single document AND that the
      # document exists and is not soft-deleted.
      #
      # Used by the HTTP layer to gate access to nested child routes on the
      # immediate parent before listing or reading its children. Differs from
      # `authorized?` in that this also verifies existence/non-deleted in the
      # same statement, so a not-found and a denied read both surface as a
      # non-disclosing `false` (callers return 404).
      def self.parent_authorized?(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : AuthContext,
        authorize_path : Array(String)? = nil,
      ) : Bool
        return true if auth_context.system?
        if auth_context.preview?
          # The preview enforcer gates on draft-domain identity. For nested
          # child routes the parent lives in the draft's namespace — existence
          # and not-deleted are verified in the same statement so a not-found
          # and a denied read both surface as a non-disclosing 404 (matching
          # the role-based path's contract).
          return false unless PreviewEnforcer.authorizes?(db, "read", domain, doc_type, doc_id, auth_context)
          return EnforcerSupport.exists_undeleted?(db, domain, doc_type, doc_id)
        end

        # App-scoped caller on a structural row: the metadata gate alone
        # decides (the role gate below would widen past the grant); the
        # existence check then runs as usual. `nil` when the caller is not
        # app-scoped or the row is not structural — the regular gate runs.
        app_gate = app_metadata_parent_gate(
          db, domain, doc_type, doc_id, auth_context, authorize_path,
        )
        return app_gate unless app_gate.nil?

        gate = EnforcerSupport.dispatch_action("read", domain, doc_type, auth_context, authorize_path)
        if gate.denied?
          # Structural metadata (B-86): the parent gate on a metadata row
          # passes when the caller's grants reach what the row describes
          # (flat gate only) — existence is still verified below.
          if authorize_path.nil? && MetadataGate.metadata_doctype?(domain, doc_type) &&
             MetadataGate.row_readable?(doc_type, doc_id, auth_context)
            EnforcerSupport.exists_undeleted?(db, domain, doc_type, doc_id)
          else
            false
          end
        elsif gate.allowed?
          EnforcerSupport.exists_undeleted?(db, domain, doc_type, doc_id)
        else
          scope_context, context_results, definition =
            EnforcerSupport.load_scope_inputs(db, domain, doc_type, auth_context)

          base_params = [domain, doc_type, doc_id] of ::DB::Any
          scope_clauses, scope_params =
            EnforcerSupport.build_permission_scope_clauses(gate.permissions, scope_context, context_results, definition, start_idx: base_params.size + 1)

          # Monotonic union (B-123): a scoped read line on the metadata
          # doctype must never remove a row the metadata gate reaches.
          scope_clauses, scope_params = parent_metadata_union(
            domain, doc_type, auth_context, authorize_path,
            scope_clauses, scope_params, base_params.size + scope_params.size + 1,
          )

          # A matching unrestricted permission produces no clause here — treated
          # as "in scope but row content is unrestricted", so the existence
          # check suffices.
          where_sql = if scope_clauses.empty?
                        "domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL"
                      else
                        "domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL AND (#{scope_clauses.join(" OR ")})"
                      end
          params = base_params + scope_params

          exists = db.query_one?(
            "SELECT 1 FROM projections WHERE #{where_sql} LIMIT 1",
            args: params,
            as: Int32
          )
          !exists.nil?
        end
      end

      # The app-scoped branch of the parent gate on a structural row:
      # the metadata gate decides readability, then existence is verified
      # in the same statement (a not-found and a denied read both surface
      # as a non-disclosing `false`). Returns `nil` when the branch does
      # not apply — a non-app caller, or any route with an authorize path.
      private def self.app_metadata_parent_gate(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : AuthContext,
        authorize_path : Array(String)?,
      ) : Bool?
        return nil unless authorize_path.nil? && MetadataGate.metadata_doctype?(domain, doc_type)
        return nil unless auth_context.app_scoped?
        return false unless MetadataGate.row_readable?(doc_type, doc_id, auth_context)
        EnforcerSupport.exists_undeleted?(db, domain, doc_type, doc_id)
      end

      # Monotonic union (B-123) for the parent gate: OR the metadata clause
      # into the scope group so a scoped read line on a metadata doctype never
      # removes a row the metadata gate reaches (flat gate only). An empty
      # scope group already passes the existence check, so it is left as-is.
      private def self.parent_metadata_union(
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        authorize_path : Array(String)?,
        scope_clauses : Array(String),
        scope_params : Array(::DB::Any),
        start_idx : Int32,
      ) : {Array(String), Array(::DB::Any)}
        if authorize_path.nil? &&
           MetadataGate.metadata_doctype?(domain, doc_type) &&
           !scope_clauses.empty?
          meta_clauses, meta_params = MetadataGate.list_clause(doc_type, auth_context, start_idx)
          # The metadata gate reaches every row — no restriction.
          return {[] of String, [] of ::DB::Any} if meta_clauses.empty?
          return {scope_clauses, scope_params} if meta_clauses == ["1=0"]

          scope_clauses << meta_clauses.first
          return {scope_clauses, scope_params + meta_params}
        end

        {scope_clauses, scope_params}
      end

      # Authorizes a sidecar list attached to a host document.
      #
      # The sidecar grant is the nested `read` permission on the host-scoped
      # path (`read hr.Employee.Comment`). Flat `read` grants on the sidecar
      # doctype (`read core.Comment`) do NOT participate — they serve the
      # flat endpoint only. Scopes are NOT evaluated here:
      # this is only the action-level gate. The row-level filter (sidecar
      # records whose `target` points at a host record the caller can
      # read) is enforced by the handler's `target` filter plus the host
      # read gate that already ran.
      #
      # Returns `true` if the nested grant authorises the list, `false`
      # otherwise. The gate is class-level (no row scope), so a `false`
      # is a resource-class denial: handlers surface it as `403`, the
      # same answer the sidecar write gates give. An unknown segment
      # answers 404 before this gate runs.
      def self.sidecar_authorized?(
        db : DB::Connection,
        host_domain : String,
        host_doctype : String,
        sidecar_domain : String,
        sidecar_doctype : String,
        auth_context : AuthContext,
      ) : Bool
        EnforcerSupport.sidecar_action_authorized?(db, "read", host_domain, host_doctype, sidecar_domain, sidecar_doctype, auth_context)
      end

      # Builds SQL WHERE fragments for list queries.
      #
      # Returns a tuple of SQL clause strings and their bound parameters.
      # On `Denied`, returns `["1=0"]`. This method serves the composed
      # fan-out surfaces (`Document::Backrefs`, `Document::Resolve`,
      # `Artifact::Refs`, the audit child feed), where one unreadable
      # doctype must narrow to nothing instead of failing the whole
      # response. The primary list endpoints answer the same gate state
      # with 403 instead (`ReadEnforcer.list_denied?`) — one gate result,
      # one answer per operation class, matching the write side. The
      # structural doctypes (`core.DocType`, `core.Domain`) are the
      # exception: on `Denied` the gate serves the rows the caller's grants
      # reach (`MetadataGate`, flat gate only — see rbac.md → Definition
      # and domain visibility).
      #
      # `start_idx` is the placeholder index for the FIRST bound parameter;
      # this lets callers compose the scope clauses with other WHERE fragments
      # that already occupy earlier placeholder positions (e.g. `domain = $1`,
      # `doc_type = $2`, parent_id filters). Defaults to 1 to preserve the
      # standalone unit-test contract.
      #
      # `authorize_path` overrides the doctype path the Layer-1 ceiling and
      # the permission dispatch check — the composition path on nested child
      # routes, the bare path on flat routes. Scope-alias expansion stays
      # leaf-based (named scopes live on the child doctype).
      #
      # `authorize_root_id` is the `core.DocType` row id a nested route
      # descends from: on a definition-plane child path (`CollectionView` /
      # `DocumentView`) a caller that reads the described doctype sees the
      # whole configuration, so no row restriction applies.
      def self.list_where_clauses(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        start_idx : Int32 = 1,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
        preload : MetadataPreload? = nil,
      ) : {Array(String), Array(::DB::Any)}
        # Definition-plane children of a readable doctype (B-86 on the nested
        # route): the configuration belongs to the doctype, so a reader of the
        # doctype reads all of it — no scope clause narrows the answer. Checked
        # first so it short-circuits ahead of the system/preview branches.
        return {[] of String, [] of ::DB::Any} if definition_child_readable?(domain, auth_context, authorize_path, authorize_root_id)

        # System bypass — no restriction
        return {[] of String, [] of ::DB::Any} if auth_context.system?

        # Preview principal — domain-scoped. Returns no restriction for
        # in-scope lists, an unsatisfiable clause for out-of-scope queries.
        return PreviewEnforcer.list_where_clauses(db, domain, doc_type, auth_context, start_idx: start_idx) if auth_context.preview?

        # Layer-1 app-grant ceiling (a present-but-unresolvable grant
        # denies) and the role dispatch collapse into one `Gate::Denied`,
        # which narrows to `1=0` here — the fan-out surfaces filter
        # silently; the primary endpoints answer 403 via `list_denied?`.
        metadata = authorize_path.nil? && MetadataGate.metadata_doctype?(domain, doc_type)

        # App-scoped caller: the list answers solely from the effective
        # scope (`MetadataGate`) — the role-line branches below would
        # widen past the grant.
        if metadata && auth_context.app_scoped?
          return MetadataGate.list_clause(doc_type, auth_context, start_idx)
        end

        gate = EnforcerSupport.dispatch_action("read", domain, doc_type, auth_context, authorize_path)

        if gate.denied?
          # Structural metadata (B-86): a caller with no read line on the
          # metadata doctype still resolves the rows its grants reach.
          return MetadataGate.list_clause(doc_type, auth_context, start_idx) if metadata
          {["1=0"], [] of ::DB::Any}
        elsif gate.allowed?
          # An unscoped child line still needs a readable parent chain: the
          # child is reached through the parent, so the parent scopes narrow
          # the list even when the child line is unrestricted.
          child_chain_where_clauses(db, domain, doc_type, auth_context, start_idx, preload: preload)
        else
          scoped_where_clauses(db, domain, doc_type, auth_context, gate, metadata, start_idx, preload: preload)
        end
      end

      # The parent-chain scope clauses for a child list (flat route), AND-ed
      # after the permission scopes. Returns `{[] , []}` for an aggregate root.
      private def self.child_chain_where_clauses(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        start_idx : Int32,
        preload : MetadataPreload? = nil,
      ) : {Array(String), Array(::DB::Any)}
        EnforcerSupport.child_parent_scope_clauses(db, domain, doc_type, auth_context, start_idx, preload: preload)
      end

      # The `Scoped` branch of `list_where_clauses`: OR-ed scope clauses at the
      # caller-requested placeholder offset, OR-ed again with the metadata
      # clause when the doctype is structural (B-123 monotonic union).
      private def self.scoped_where_clauses(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        gate : EnforcerSupport::GateResult,
        metadata : Bool,
        start_idx : Int32,
        preload : MetadataPreload? = nil,
      ) : {Array(String), Array(::DB::Any)}
        scope_context, context_results, definition =
          EnforcerSupport.load_scope_inputs(db, domain, doc_type, auth_context, preload: preload)

        # Build OR-ed WHERE clauses from scopes at the caller-requested
        # placeholder offset.
        #
        # `Scoped.permissions` cannot include unrestricted permissions by
        # construction (`AuthContext#can?` returns `All` if any matched
        # permission is unrestricted). When the leaf has scoped permissions,
        # an empty `clauses` here means every scope failed to expand (unknown
        # alias or doctype defn missing) — fail closed. An empty permission
        # list is the chain-only case: the leaf is unrestricted and the parent
        # chain clause does the narrowing.
        clauses, params =
          EnforcerSupport.build_permission_scope_clauses(gate.permissions, scope_context, context_results, definition, start_idx: start_idx)

        # A list can include tombstones (the trash listing). A pruned
        # tombstone has lost its payload, so a content-based scope must fail
        # closed: an absent field would otherwise satisfy a predicate that
        # did not match before the prune.
        guard = EnforcerSupport.pruned_tombstone_guard
        scoped_group = clauses.empty? ? nil : EnforcerSupport.guarded_scope_group(clauses, guard)

        # Monotonic union (B-123): a scoped read line on the metadata
        # doctype must never remove a row the metadata gate reaches. OR the
        # scope clause with the metadata clause (flat gate only).
        if metadata
          meta_clauses, meta_params =
            MetadataGate.list_clause(doc_type, auth_context, start_idx + params.size)
          # The metadata gate reaches every row — no restriction.
          return {[] of String, [] of ::DB::Any} if meta_clauses.empty?
          unless meta_clauses == ["1=0"]
            scoped_sql = scoped_group || "1=0"
            return {["(#{scoped_sql} OR #{meta_clauses.first})"], params + meta_params}
          end
        end

        return {["1=0"], [] of ::DB::Any} if clauses.empty? && !gate.permissions.empty?

        # A child list is also narrowed by its parent chain: the row must sit
        # under parents that satisfy every ancestor scope. The chain clauses
        # are AND-ed after the permission OR group, so they cannot become OR
        # alternatives to it.
        chain_clauses, chain_params = child_chain_where_clauses(
          db, domain, doc_type, auth_context, start_idx + params.size, preload: preload
        )
        where = [] of String
        where << scoped_group if scoped_group
        where.concat(chain_clauses)

        # Neither a leaf scope nor a chain clause: unrestricted.
        return {[] of String, [] of ::DB::Any} if where.empty?

        {where, params + chain_params}
      end

      # True when the caller holds no read permission on the doctype at all
      # (role denial or layer-1 app-grant ceiling) on a flat, non-metadata
      # doctype — the class-level denial the primary list endpoints answer
      # with 403, the same gate state the write side denies with 403. The
      # structural metadata doctypes are excluded: their lists stay
      # governed by the metadata gate (B-86) and never answer 403. Pure
      # permission arithmetic — no database access, no row scope.
      #
      # `authorize_root_id` is the `core.DocType` row id a nested route
      # descends from. When the composition path targets a definition-plane
      # child (`CollectionView` / `DocumentView`), reading the described
      # doctype is enough — the same rule B-86 applies on the flat route.
      def self.list_denied?(
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Bool
        return false if auth_context.system? || auth_context.preview?
        return false if authorize_path.nil? && MetadataGate.metadata_doctype?(domain, doc_type)
        return false if definition_child_readable?(domain, auth_context, authorize_path, authorize_root_id)

        EnforcerSupport.dispatch_action("read", domain, doc_type, auth_context, authorize_path).denied?
      end

      # True when the caller holds no read permission on the doctype at all —
      # the same gate state that makes the list endpoints answer 403
      # (`list_denied?`) and the single-read gate (`Document::Read`) too.
      # Unlike `list_denied?` this keeps the structural-metadata carve-out
      # (B-86): a caller whose grants reach structural rows reads them
      # through the metadata gate. Field aggregates consult
      # this so a no-grant caller gets the empty-set aggregate instead of
      # per-field 403 / 422 distinctions that would enumerate field names
      # and sensitivity tags.
      #
      # Pure permission arithmetic — no database access, no row scope. A
      # scoped grant is NOT a denial here: a scoped caller holds a grant and
      # keeps the documented field-tag ordering. Preview principals gate
      # through `PreviewEnforcer` (and see every field), so they answer
      # `false`.
      def self.read_denied?(
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Bool
        return false if auth_context.system? || auth_context.preview?

        # The structural doctypes mirror their list gate (B-86): a caller
        # whose grants reach structural rows holds them for aggregates too.
        if authorize_path.nil? && MetadataGate.metadata_doctype?(domain, doc_type)
          reachable = MetadataGate.collection_reachable?(doc_type, auth_context)
          # App-scoped caller: the metadata gate alone decides — the role
          # dispatch below would widen past the grant.
          return !reachable if auth_context.app_scoped?
          return false if reachable
        end

        # Definition-plane children of a readable doctype — see `list_denied?`.
        return false if definition_child_readable?(domain, auth_context, authorize_path, authorize_root_id)

        EnforcerSupport.dispatch_action("read", domain, doc_type, auth_context, authorize_path).denied?
      end

      # Enumerates live `core.DocType` rows in deterministic keyset batches.
      # Domain and live-domain predicates are applied in SQL. The iterator
      # continues until the final short batch, so it never silently truncates
      # the doctype set.
      def self.each_doctype_batch(
        db : DB::Connection,
        domain : String? = nil,
        live_domains_only : Bool = false,
        batch_size : Int32 = DOCTYPE_BATCH_SIZE,
        & : Array(DoctypeRow) -> Nil
      ) : Nil
        unless batch_size >= 1 && batch_size <= MAX_DOCTYPE_BATCH_SIZE
          raise ArgumentError.new("Doctype batch size must be between 1 and #{MAX_DOCTYPE_BATCH_SIZE}")
        end

        after_id : String? = nil
        loop do
          rows = doctype_batch(db, domain, live_domains_only, after_id, batch_size)
          break if rows.empty?
          # Yield directly so a consumer can stop at its own result cap.
          yield rows
          after_id = rows.last.id
          break if rows.size < batch_size
        end
      end

      # Enumerates readable doctypes in bounded batches. The optional domain
      # and live-domain filters are pushed into the same SQL iterator used by
      # search. Preview binding remains a hard domain boundary.
      def self.each_readable_doctype(
        db : DB::Connection,
        auth_context : AuthContext,
        domain : String? = nil,
        live_domains_only : Bool = false,
        batch_size : Int32 = DOCTYPE_BATCH_SIZE,
        & : Array({String, String}) -> Nil
      ) : Nil
        preview_domain = auth_context.preview? ? auth_context.preview_domain : nil
        return if auth_context.preview? && preview_domain.nil?
        if preview_domain && domain && preview_domain != domain
          return
        end
        enumeration_domain = preview_domain || domain

        each_doctype_batch(
          db,
          domain: enumeration_domain,
          live_domains_only: live_domains_only,
          batch_size: batch_size,
        ) do |rows|
          pairs = [] of {String, String}
          rows.each do |row|
            if pair = readable_pair(row, auth_context, preview_domain)
              pairs << pair
            end
          end
          yield pairs unless pairs.empty?
        end
      end

      # Applies the full read gate to one enumerated row. The app-grant
      # ceiling stays in this check, so a ceiling-denied doctype is skipped.
      private def self.readable_pair(
        row : DoctypeRow,
        auth_context : AuthContext,
        preview_domain : String?,
      ) : {String, String}?
        owner = row.domain
        return nil unless owner
        split = Util::QualifiedRef.split_doctype?(row.id)
        return nil unless split
        doctype = split[1]
        return nil if preview_domain && owner != preview_domain
        return {owner, doctype} if auth_context.system? || auth_context.preview?
        return nil if EnforcerSupport.dispatch_action("read", owner, doctype, auth_context).denied?
        {owner, doctype}
      end

      # Compatibility array form for the remaining AgentTools::Read wrapper.
      # New code must consume `each_readable_doctype` to keep enumeration
      # bounded.
      def self.readable_doctypes(db : DB::Connection, auth_context : AuthContext) : Array({String, String})
        pairs = [] of {String, String}
        each_readable_doctype(db, auth_context) { |batch| pairs.concat(batch) }
        pairs
      end

      # Reads one keyset batch of doctype metadata rows.
      private def self.doctype_batch(
        db : DB::Connection,
        domain : String?,
        live_domains_only : Bool,
        after_id : String?,
        batch_size : Int32,
      ) : Array(DoctypeRow)
        params = [] of ::DB::Any
        where_sql = "projections.domain = 'core' AND projections.doc_type = 'DocType' AND projections.deleted_at IS NULL"
        if domain
          params << domain
          where_sql += " AND projections.content->>'domain' = $#{params.size}"
        end
        if live_domains_only
          where_sql += " AND EXISTS (" \
                       "SELECT 1 FROM projections domain_row " \
                       "WHERE domain_row.domain = 'core' AND domain_row.doc_type = 'Domain' " \
                       "AND domain_row.id = projections.content->>'domain' " \
                       "AND domain_row.deleted_at IS NULL " \
                       "AND (domain_row.content->>'draft' IS NULL OR domain_row.content->>'draft' != 'true')" \
                       ")"
        end
        if after_id
          params << after_id
          where_sql += " AND projections.id > $#{params.size}"
        end
        params << batch_size

        rows = [] of DoctypeRow
        db.query_all(
          "SELECT projections.id, projections.content->>'domain' AS owner " \
          "FROM projections WHERE #{where_sql} " \
          "ORDER BY projections.id ASC LIMIT $#{params.size}",
          args: params,
        ) do |rs|
          rows << DoctypeRow.new(id: rs.read(String), domain: rs.read(String?))
        end
        rows
      end

      # Applies the field-level read mask based on the active role's visible_tags.
      # Delegates to the shared recursive walker (`RBAC::FieldVisibility`):
      # invisible fields are omitted at every nesting level, unknown content
      # keys are omitted for Real principals, and System / Preview see the
      # content raw.
      def self.mask_content(
        content : JSON::Any,
        auth_context : AuthContext,
        definition : Doctype::DoctypeDefinition,
      ) : JSON::Any
        FieldVisibility.mask_content(content, auth_context, definition)
      end

      # Field-level visibility for one field under the given auth context.
      # Delegates to the shared walker (`RBAC::FieldVisibility`), which
      # keeps the read-mask bypasses — system and preview principals see
      # every field, as does a role carrying the wildcard tag on the target
      # doctype — and falls back to the `field_def.tags || ["default"]`
      # tag-subset check for Real principals. Shared by the row read mask,
      # the aggregate field-tag guard, and the write guards: an aggregate
      # returns no rows, so the mask alone cannot protect a tagged field.
      def self.field_visible?(
        auth_context : AuthContext,
        definition : Doctype::DoctypeDefinition,
        field_def : Doctype::FieldDefinition,
      ) : Bool
        FieldVisibility.field_visible?(auth_context, definition, field_def)
      end

      # The definition-child rule shared by the three read gates: a nested
      # route under `core.DocType` whose composition path targets
      # `CollectionView` / `DocumentView` is readable by anyone who can read
      # the doctype the path descends from. `authorize_root_id` carries that
      # doctype's row id — absent on flat routes and on every other path.
      private def self.definition_child_readable?(
        domain : String,
        auth_context : AuthContext,
        authorize_path : Array(String)?,
        authorize_root_id : String?,
      ) : Bool
        path = authorize_path
        root_id = authorize_root_id
        return false unless domain == "core"
        return false if path.nil? || root_id.nil?

        MetadataGate.definition_child_readable?(path, root_id, auth_context)
      end
    end
  end
end
