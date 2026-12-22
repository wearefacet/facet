# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "json"
require "./scope_context"
require "./permission"
require "./scope_predicate"
require "./metadata_preload"
require "./app_scope"
require "./metadata_gate"
require "../doctype/doctype_definition"

module Facet
  module RBAC
    # Internal support code shared by ReadEnforcer and WriteEnforcer.
    #
    # Not part of the public enforcer API — call the enforcers, not this
    # module, from route and service code.
    module EnforcerSupport
      # Tagged outcome of the layered permission gate.
      enum Gate
        # No permission grants the action (or the layer-1 app-grant ceiling
        # blocks it). Fail closed.
        Denied
        # A matched permission is unrestricted — the action is allowed
        # without row-content checks.
        Allowed
        # Matched permissions carry scope aliases; the caller evaluates the
        # row content against them. `GateResult#permissions` holds them.
        Scoped
      end

      # The gate outcome plus the matched scope permissions — filled when
      # the gate is `Scoped`, empty otherwise.
      record GateResult, gate : Gate, permissions : Array(Permission) = [] of Permission do
        def denied? : Bool
          gate.denied?
        end

        def allowed? : Bool
          gate.allowed?
        end

        def scoped? : Bool
          gate.scoped?
        end
      end

      # One dispatcher for the layered permission gate shared by the read
      # and write enforcers:
      #
      # 1. System bypass — always allowed.
      # 2. Layer-1 app-grant ceiling — a present-but-unresolvable grant
      #    denies (the enforcers surface this as a non-disclosing deny).
      # 3. Permission dispatch — `can?` on the flat action path.
      #
      # `doctype_path` overrides the target path both gates check. It
      # defaults to the bare `[doc_type]` (the flat-route rule). Nested
      # child routes pass the composition path from the aggregate root
      # (`["WorkOrder", "WorkLog"]`) and sidecar routes the host-scoped path
      # (`["Employee", "Comment"]`). The two shapes resolve differently:
      #
      # - **Sidecar path** — the host line covers the nested grant by prefix
      #   (`read hr.Employee` ⇒ `read hr.Employee.Comment`). No nested line
      #   exists in the role config, so the prefix is the only grant.
      # - **Document-child path** — every level must carry its own line
      #   (`read on crm.Opportunity` AND `read on crm.OpportunityTask`). A
      #   parent line does NOT cover a child doctype: children are reached
      #   through the parent, but each level is a separate grant.
      #
      # `sidecar_path: true` selects the sidecar shape. Without it a
      # multi-level path is a document-child chain.
      #
      # The preview tier stays at the call sites — only some surfaces
      # consult `PreviewEnforcer`, and each needs a different call there.
      def self.dispatch_action(
        action : String,
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        doctype_path : Array(String)? = nil,
        sidecar_path : Bool = false,
      ) : GateResult
        return GateResult.new(Gate::Allowed) if auth_context.system?
        path = MetadataGate.permission_path(domain, doctype_path || [doc_type])
        return GateResult.new(Gate::Denied) unless auth_context.app_grant_permits?(action, domain, path)

        # Sidecar grants are host-derived (no nested config line), so the
        # whole path resolves through one prefix match.
        return gate_from_can_result(auth_context.can?(action, domain, path)) if sidecar_path

        # Definition-plane children of `core.DocType` (the listing surfaces and
        # presentation templates) are configuration, not document-plane
        # composition: reading/writing the described doctype governs them, so
        # no separate ancestor line is required. A grant on the child doctype
        # (the bare leaf line role authors write, and the frontend checks) or
        # on the composition path (the parent prefix) governs them — resolve
        # on both and union the outcomes (the B-86 carve-out the read gates
        # already keep).
        if definition_child_path?(domain, path)
          return union_gates(
            definition_child_authorization_paths(domain, path).map do |auth_path|
              gate_from_can_result(auth_context.can?(action, domain, auth_path))
            end
          )
        end

        # The structural metadata doctypes are governed by the metadata gate,
        # not by document composition: a `core.DocType` row under `core.Domain`
        # is a registry entry, not a document child. Resolve on the leaf path.
        if domain == "core" && (path.last == "DocType" || path.last == "Domain")
          return gate_from_can_result(auth_context.can?(action, domain, [path.last]))
        end

        # Document paths need an app grant at each bare level.
        # Sidecar and metadata paths returned above keep their own rules.
        return GateResult.new(Gate::Denied) unless app_chain_reaches?(auth_context.app_grant, action, domain, path)

        # Document children: one role gate per level, all must pass.
        chain_gate(action, domain, path, auth_context)
      end

      # MetadataGate owns the definition-child list.
      private def self.definition_child_path?(domain : String, path : Array(String)) : Bool
        domain == "core" && MetadataGate.definition_child_path?(path)
      end

      # The authorization paths for a definition-plane child of `core.DocType`:
      # the bare leaf doctype (the line role authors write, and the frontend
      # checks) and the composition path (the parent prefix). A grant on
      # either governs the child. Any other path resolves on itself.
      def self.definition_child_authorization_paths(domain : String, path : Array(String)) : Array(Array(String))
        return [path] unless definition_child_path?(domain, path)
        [[path.last], path]
      end

      # Unions the outcomes of several gates over the same action: `Denied`
      # only when every gate denies, `Allowed` when any gate is unrestricted,
      # otherwise `Scoped` with the union of the scoped permissions.
      private def self.union_gates(gates : Array(GateResult)) : GateResult
        return GateResult.new(Gate::Denied) if gates.all?(&.denied?)
        return GateResult.new(Gate::Allowed) if gates.any?(&.allowed?)
        GateResult.new(Gate::Scoped, gates.select(&.scoped?).flat_map(&.permissions))
      end

      # The per-level chain gate for a document-child path. Every level of
      # `path` must carry its own line for `action` — a line on an ancestor
      # level never covers a descendant, and a line on the full nested path
      # does not substitute for the per-level lines.
      #
      # Level matching is **exact**: level `k` (`path[0..k]`) matches a line
      # whose path equals that level's path, or a wildcard line
      # (`domain.*` / `*.*`). This is what makes `read on crm.Opportunity` a
      # grant on the Opportunity level only, never on `OpportunityTask`.
      #
      # The returned `GateResult` is:
      #
      # - `Denied` when any level has no matching line;
      # - `Allowed` when every level's match is unrestricted (no scope);
      # - `Scoped` with the union of the levels' scoped permissions when at
      #   least one level is scoped. The caller evaluates each level's scope
      #   against that level's row.
      private def self.chain_gate(
        action : String,
        domain : String,
        path : Array(String),
        auth_context : AuthContext,
      ) : GateResult
        role = case principal = auth_context.principal
               when Principal::Real then principal.active_role
               else
                 return GateResult.new(Gate::Allowed)
               end

        # Only the leaf level's scope applies to the row being checked: the
        # ancestor levels' scopes are evaluated against their own rows by
        # `parent_chain_scope_clauses`. Mixing them here would evaluate a
        # parent's predicate against the child row's content.
        leaf_perms = [] of Permission
        scoped = [] of Permission

        path.each_with_index do |level_doctype, idx|
          matching = level_matches(role.permissions, action, domain, level_doctype)

          return GateResult.new(Gate::Denied) if matching.empty?
          next if matching.any?(&.unrestricted?)

          scoped.concat(matching)
          leaf_perms = matching if idx == path.size - 1
        end

        # A scoped ancestor with an unscoped leaf still yields `Scoped`, but
        # the row-level clause is the leaf's (empty here → unrestricted row
        # content, the chain clause does the parent narrowing).
        if scoped.empty?
          GateResult.new(Gate::Allowed)
        else
          GateResult.new(Gate::Scoped, leaf_perms)
        end
      end

      # True when every level of a document-child `path` carries at least one
      # line for `action` that matches that level — the same per-level
      # arithmetic `chain_gate` applies on its deny branch. Pure permission
      # arithmetic: no database, no auth context. App discovery runs it
      # against the role's own lines when it walks composition children, so
      # the payload's doctype set cannot drift from what enforcement allows.
      # A level whose only lines are scoped still counts as reached — row
      # scoping narrows rows, it never class-denies.
      def self.chain_reaches?(permissions : Array(Permission), action : String, domain : String, path : Array(String)) : Bool
        path.all? { |level_doctype| !level_matches(permissions, action, domain, level_doctype).empty? }
      end

      # True when the app scope grants `action` at every bare level.
      # A bare-domain or wildcard entry covers every level. A parent entry
      # does not cover a child. `nil` means that no app ceiling applies.
      def self.app_chain_reaches?(grant : EffectiveScope?, action : String, domain : String, path : Array(String)) : Bool
        return true if grant.nil?

        path.all? do |level_doctype|
          grant.entries.any? do |entry|
            app_level_match?(entry, action, domain, level_doctype)
          end
        end
      end

      # True when one app entry grants one bare level.
      private def self.app_level_match?(entry : EffectiveScope::Entry, action : String, domain : String, level_doctype : String) : Bool
        return false unless entry.domain == domain
        return false unless entry.actions.includes?(action)
        return true if entry.path.empty?
        return true if entry.path == [Permission::WILDCARD_DOCTYPE]
        entry.path == [level_doctype]
      end

      # The role lines that grant `action` at one composition level: exact
      # level matching (`level_match?`), carve-outs already subtracted.
      private def self.level_matches(permissions : Array(Permission), action : String, domain : String, level_doctype : String) : Array(Permission)
        permissions.select do |perm|
          perm.matches_action?(action) && level_match?(perm, domain, level_doctype)
        end
      end

      # True when `perm` grants exactly one level: a line whose path is the
      # bare doctype at that level (`fieldops.WorkOrder`, `fieldops.WorkLog`),
      # or a wildcard line. A line on a deeper composition path
      # (`fieldops.WorkOrder.WorkLog`) is NOT a level grant — it does not
      # cover the parent level. `except` carve-outs subtract as usual.
      #
      # A bare-domain line (`"on": "hr"`, `path: []`) is the domain-wide
      # scope: it covers every doctype in the domain, so it grants every
      # level of a document-child path. `Permission#matches_path?` treats the
      # empty path as a prefix of everything; the chain gate must agree, or a
      # domain-wide role would lose all document access.
      private def self.level_match?(perm : Permission, domain : String, level_doctype : String) : Bool
        return false if perm.matches_except?(domain, [level_doctype])
        return true if perm.domain == Permission::WILDCARD_DOMAIN
        return false unless perm.domain == domain
        return true if perm.path == [Permission::WILDCARD_DOCTYPE]
        return true if perm.path.empty?
        perm.path == [level_doctype]
      end

      # Maps a raw `CanResult` to a `GateResult`.
      private def self.gate_from_can_result(result : CanResult) : GateResult
        case result
        when CanResult::Denied
          GateResult.new(Gate::Denied)
        when CanResult::All
          GateResult.new(Gate::Allowed)
        else
          GateResult.new(Gate::Scoped, result.as(CanResult::Scoped).permissions)
        end
      end

      # Authorizes a sidecar operation attached to a host document.
      #
      # The sidecar grant is the nested grant on the host-scoped path
      # (e.g. `read hr.Employee.Comment`). Flat grants on the sidecar
      # doctype (`core.Comment`) do NOT participate here — they serve the
      # flat `/Api/core/Comment` endpoint only. The nested path is
      # prefix-matched, so a host permission implies the nested grant for
      # the same action (`read hr.Employee` ⇒ `read hr.Employee.Comment`).
      #
      # Row-level filtering (sidecar records whose `target` points at a host
      # record the caller can reach) is enforced by the handler's `target`
      # filter plus the host gate that already ran. A `false` here is a
      # class-level denial (no nested grant at all) — handlers surface it
      # as `403`, matching the sidecar write gates.
      def self.sidecar_action_authorized?(
        db : DB::Connection,
        action : String,
        host_domain : String,
        host_doctype : String,
        sidecar_domain : String,
        sidecar_doctype : String,
        auth_context : AuthContext,
      ) : Bool
        return true if auth_context.system?
        return PreviewEnforcer.authorizes?(db, action, sidecar_domain, sidecar_doctype, nil, auth_context) if auth_context.preview?

        # Nested grant on the host-scoped path (`hr.Employee.Comment`).
        # Sidecar paths keep the host-derived prefix rule. A scope on the
        # nested sidecar target is not enforceable and fails closed. A scoped
        # host-prefix grant keeps the existing host-gate behavior.
        nested_path = [host_doctype, sidecar_doctype]
        return false unless auth_context.app_grant_permits?(action, host_domain, nested_path)

        case result = auth_context.can?(action, host_domain, nested_path)
        in CanResult::Denied
          false
        in CanResult::All
          true
        in CanResult::Scoped
          result.permissions.any? { |permission| permission.path.size < nested_path.size }
        in CanResult
          false
        end
      end

      # Loads the per-(domain, doctype) inputs the scope evaluators need.
      # Returns `{scope_context, context_results, definition}` in that order.
      # The definition is nilable — `DefinitionStore.fetch` returns `nil`
      # for an unknown, deleted, or corrupt doctype, and the scope evaluators
      # treat `nil` as "no definition-scoped expansion".
      def self.load_scope_inputs(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        preload : MetadataPreload? = nil,
      ) : {ScopeContext, Hash(String, Array(String)), Doctype::DoctypeDefinition?}
        if preload
          scope_context = preload.scope_context
          definition = preload.definition(domain, doc_type)
        else
          scope_context = ScopeContext.load(db, auth_context.account_id)
          definition = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        end
        context_results = ContextResolver.resolve_for_domain(db, domain, scope_context, preload: preload)
        {scope_context, context_results, definition}
      end

      # Returns true if a projection row exists and is not soft-deleted.
      def self.exists_undeleted?(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Bool
        exists = db.query_one?(
          "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL LIMIT 1",
          domain, doc_type, doc_id,
          as: Int32
        )
        !exists.nil?
      end

      # Builds OR-ed scope clauses for a set of matching permissions.
      #
      # For each permission, expands every alias on the permission to a
      # predicate map. Aliases on the same permission are OR-ed within a
      # parenthesised group; permissions themselves are then OR-ed by the
      # caller's `clauses.join(" OR ")`.
      #
      # `start_idx` is the placeholder index for the FIRST bound parameter;
      # this lets callers compose the scope clauses with other WHERE fragments
      # (e.g. `domain = $1 AND ... AND (<scopes>)` for `parent_authorized?`).
      #
      # Returns `{clauses, params}`. Empty `clauses` means no scope predicate
      # applied (every matching permission is unrestricted OR every scope
      # failed to expand — caller disambiguates).
      def self.build_permission_scope_clauses(
        perms : Array(Permission),
        scope_context : ScopeContext,
        context_results : Hash(String, Array(String)),
        definition : Doctype::DoctypeDefinition?,
        start_idx : Int32,
      ) : {Array(String), Array(::DB::Any)}
        clauses = [] of String
        params = [] of ::DB::Any
        idx = start_idx

        perms.each do |perm|
          # Unrestricted permission: matches everything, no clause needed.
          # Caller relies on the empty-clauses case to mean "no restriction".
          next if perm.unrestricted?

          predicates_list = ScopeExpander.expand_all(perm, definition)
          # Unknown alias: fail closed — emit an unsatisfiable clause.
          if predicates_list.nil?
            clauses << "1=0"
            next
          end

          # Build one AND-clause per alias on this permission, then OR them
          # together inside a parenthesised group so the outer join (which
          # OR-s across permissions) preserves the per-permission grouping.
          perm_clauses = [] of String
          predicates_list.each do |predicates|
            clause_sql, clause_params, next_idx =
              build_scope_sql(predicates, scope_context, context_results, idx, definition)
            if clause_sql
              perm_clauses << clause_sql
              params.concat(clause_params)
              idx = next_idx
            else
              # Empty predicate map (named scope with empty `where`) means
              # this alias matches every row — the entire OR-group therefore
              # matches every row. Emit nothing for this permission.
              perm_clauses.clear
              break
            end
          end

          next if perm_clauses.empty?
          if perm_clauses.size == 1
            clauses << perm_clauses[0]
          else
            clauses << "(#{perm_clauses.join(" OR ")})"
          end
        end

        {clauses, params}
      end

      # Builds a SQL WHERE fragment from an expanded named scope's parsed
      # predicates. Delegates to the shared `RBAC::ScopePredicateSql`
      # compiler (the same semantics `ContextResolver` uses), so the
      # single-row and list surfaces agree on operator behaviour.
      #
      # Returns `{clause, params, next_idx}` where `next_idx` is the placeholder
      # index after the last parameter this clause bound. A `nil` clause means
      # the predicate list is empty (matches every row).
      private def self.build_scope_sql(
        predicates : Array(ScopePredicate),
        scope_context : ScopeContext,
        context_results : Hash(String, Array(String)),
        start_idx : Int32,
        definition : Doctype::DoctypeDefinition?,
      ) : {String?, Array(::DB::Any), Int32}
        ScopePredicateSql.build_clauses(
          predicates, scope_context, context_results, start_idx, definition
        )
      end

      # The single-row scope gate shared by `ReadEnforcer.authorized?` and
      # `WriteEnforcer.authorize_existing`.
      #
      # One engine for both answers: the row is authorised when it exists,
      # is not soft-deleted, and satisfies the OR-ed scope clauses of the
      # caller's matched permissions — compiled by the same
      # `RBAC::ScopePredicateSql` the list path uses. The reserved tokens
      # (`$doc_id`, `$parent_id`) therefore behave identically on the
      # single-row and list surfaces.
      #
      # Gate arithmetic: `Denied` → `false`, `Allowed` (unrestricted
      # permission) → the existence check alone, `Scoped` → the existence
      # check AND the scope clauses. An empty clause list (unrestricted
      # permission, or every alias expanding to an empty `where`) also
      # leaves only the existence check. A row that does not exist answers
      # `false` — callers surface that as a non-disclosing 404.
      #
      # The preview tier stays at the call sites — each enforcer passes a
      # different call to `PreviewEnforcer`.
      #
      # `include_deleted` relaxes the live-row predicate: the target row and
      # every ancestor in its parent chain are matched whether or not they are
      # tombstoned. The restore preflight sets it — the rows it authorizes are
      # exactly the tombstones the restore brings back, so a `deleted_at IS
      # NULL` predicate can never pass. Every other caller keeps the default
      # (`false`), so a tombstoned row stays invisible to ordinary reads and
      # writes.
      #
      # `expected_state` binds the answer to one projection version. When it is
      # set, both query branches require `state = expected_state`, so a row that
      # a concurrent write moved into scope after the caller fetched it cannot
      # authorize the older content.
      def self.row_authorized?(
        db : DB::Connection,
        action : String,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : AuthContext,
        authorize_path : Array(String)? = nil,
        include_deleted : Bool = false,
        expected_state : String? = nil,
      ) : Bool
        return true if auth_context.system?

        gate = dispatch_action(action, domain, doc_type, auth_context, authorize_path)
        return false if gate.denied?

        # The parent chain is checked even when the leaf gate is `Allowed`: an
        # unscoped child line does not make the parent readable. `Allowed`
        # skips only the leaf scope clause, not the chain.
        if gate.allowed?
          base_params = [domain, doc_type, doc_id] of ::DB::Any
          state_clause = state_binding_clause(base_params, expected_state)

          chain_clauses, chain_params = child_parent_scope_clauses(
            db, domain, doc_type, auth_context, start_idx: base_params.size + 1, include_deleted: include_deleted
          )
          # A root row with no parent chain is allowed without a query only
          # when no state binding was requested.
          return true if chain_clauses.empty? && state_clause.nil?

          where_parts = ["domain = $1", "doc_type = $2", "id = $3"]
          where_parts << state_clause if state_clause
          where_parts << "deleted_at IS NULL" unless include_deleted
          where_parts.concat(chain_clauses)

          exists = db.query_one?(
            "SELECT 1 FROM projections WHERE #{where_parts.join(" AND ")} LIMIT 1",
            args: base_params + chain_params,
            as: Int32
          )
          return !exists.nil?
        end

        scope_context, context_results, definition =
          load_scope_inputs(db, domain, doc_type, auth_context)

        base_params = [domain, doc_type, doc_id] of ::DB::Any
        state_clause = state_binding_clause(base_params, expected_state)

        scope_clauses, scope_params =
          build_permission_scope_clauses(gate.permissions, scope_context, context_results, definition, start_idx: base_params.size + 1)

        # A child doctype is reachable only through its ancestors: the row
        # must sit under a parent chain that satisfies every ancestor level's
        # scope. This applies on the flat route too — the endpoint is a
        # convenience, never an access path that skips the parent.
        chain_clauses, chain_params = child_parent_scope_clauses(
          db, domain, doc_type, auth_context, start_idx: base_params.size + scope_params.size + 1, include_deleted: include_deleted
        )

        # The permission scopes are OR-ed within their own group; the parent
        # chain clauses are AND-ed after it. Joining them all with `AND`
        # would AND the permission alternatives together.
        where_parts = ["domain = $1", "doc_type = $2", "id = $3"]
        where_parts << state_clause if state_clause
        where_parts << "deleted_at IS NULL" unless include_deleted
        unless scope_clauses.empty?
          where_parts << guarded_scope_group(scope_clauses, include_deleted ? pruned_tombstone_guard : nil)
        end
        where_parts.concat(chain_clauses)

        exists = db.query_one?(
          "SELECT 1 FROM projections WHERE #{where_parts.join(" AND ")} LIMIT 1",
          args: base_params + scope_params + chain_params,
          as: Int32
        )
        !exists.nil?
      end

      # A pruned tombstone has lost its payload (`content = '{}'`). A
      # content-based scope predicate can then match an absent field (for
      # example `$null`) that did not match before the prune, which would
      # widen visibility. This guard fails every scoped check closed on a
      # pruned tombstone. Only an explicit `payload_pruned: false` marker
      # proves the payload is still present: legacy empty tombstones without
      # the marker stay fail-closed. It uses literals only, so it adds no bind
      # parameter. `alias_name` qualifies the columns inside an ancestor
      # subquery.
      def self.pruned_tombstone_guard(alias_name : String? = nil) : String
        prefix = alias_name ? "#{alias_name}." : ""
        "NOT (#{prefix}deleted_at IS NOT NULL AND #{prefix}content = '{}'::jsonb AND #{prefix}meta->>'payload_pruned' IS DISTINCT FROM 'false')"
      end

      # Joins one scope clause group and AND-s the given guard when present.
      # An already unsatisfiable group (`1=0`) keeps its plain form.
      def self.guarded_scope_group(clauses : Array(String), guard : String?) : String
        group = "(#{clauses.join(" OR ")})"
        return group if guard.nil? || clauses == ["1=0"]
        "(#{group} AND #{guard})"
      end

      # Appends the expected projection state to the base bind parameters and
      # returns its `state = $N` clause, or nil when no state binding is set.
      private def self.state_binding_clause(
        base_params : Array(::DB::Any),
        expected_state : String?,
      ) : String?
        return nil if (state = expected_state).nil?
        base_params << state
        "state = $#{base_params.size}"
      end

      # Resolves the ancestor doctype chain of a child doctype, from the
      # aggregate root down to the immediate parent.
      #
      # Walks `member_of` up from `doc_type` (e.g. `OpportunityTask` →
      # `Opportunity`), so a one-level child answers `["Opportunity"]` and a
      # two-level child answers `["Customer", "Contact"]`. Returns an empty
      # array for an aggregate root or an unknown doctype — the caller then
      # adds no parent chain restriction.
      #
      # Guards against a malformed cyclic `member_of` chain with a depth cap:
      # composition is validated at publish time, so a cycle here means a
      # corrupt definition, and the enforcer fails closed by returning the
      # chain it walked so far.
      MAX_PARENT_DEPTH = 8

      def self.parent_chain(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        preload : MetadataPreload? = nil,
      ) : Array(String)
        chain = [] of String
        current = doc_type

        MAX_PARENT_DEPTH.times do
          defn = preload ? preload.definition(domain, current) : Doctype::DefinitionStore.fetch(db, "#{domain}.#{current}")
          break if defn.nil?
          parent = defn.member_of
          break if parent.nil?
          chain.unshift(parent)
          current = parent
        end

        chain
      end

      # The ancestor doctypes whose rows and definition can change the set of
      # readable rows of `doc_type`: the composition chain minus the
      # metadata-exempt doctypes (structural metadata and definition-plane
      # children of `core.DocType`). Collection ETag validators fold these
      # rows and definitions in, so an ancestor mutation or scope-definition
      # edit rotates a child list validator.
      def self.authorization_parent_chain(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        preload : MetadataPreload? = nil,
      ) : Array(String)
        chain = parent_chain(db, domain, doc_type, preload: preload)
        return [] of String if chain.empty?
        return [] of String if metadata_chain_exempt?(domain, doc_type, chain)
        chain
      end

      # The parent-chain scope clause for a child row (see
      # `parent_chain_scope_clauses`), resolving the chain from the doctype
      # definition.
      #
      # Returns `{clauses, params}`; an empty clause list means the doctype is
      # an aggregate root (no ancestors).
      def self.child_parent_scope_clauses(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        auth_context : AuthContext,
        start_idx : Int32,
        include_deleted : Bool = false,
        preload : MetadataPreload? = nil,
      ) : {Array(String), Array(::DB::Any)}
        chain = parent_chain(db, domain, doc_type, preload: preload)
        return {[] of String, [] of ::DB::Any} if chain.empty?

        # Structural metadata (`core.DocType`, `core.Domain`) and the
        # definition-plane children of `core.DocType` are governed by the
        # metadata gate, not by document composition. `core.DocType` is a
        # `member_of: Domain` registry row, but that linkage is not a document
        # parent chain — applying it would demand a `read core.Domain` line
        # just to resolve a reference to a doctype definition.
        return {[] of String, [] of ::DB::Any} if metadata_chain_exempt?(domain, doc_type, chain)

        parent_chain_scope_clauses(db, domain, chain, auth_context, start_idx, include_deleted: include_deleted, preload: preload)
      end

      # True when a child doctype's parent chain must not narrow its rows: the
      # structural metadata doctypes and the definition-plane children of
      # `core.DocType`.
      private def self.metadata_chain_exempt?(domain : String, doc_type : String, chain : Array(String)) : Bool
        return true if domain == "core" && (doc_type == "DocType" || doc_type == "Domain")
        definition_child_path?(domain, [chain.last, doc_type])
      end

      # Builds the parent-chain scope clause for a child row.
      #
      # A child row is reachable only through its ancestors. For every
      # ancestor level, the ancestor row reached by walking
      # `meta->>'parent_id'` must exist, be live, and satisfy that level's
      # scope line.
      #
      # `parent_types` lists the ancestor doctypes from the root down to the
      # immediate parent (`["Customer"]` for a one-level child,
      # `["Customer", "Contact"]` for a two-level child).
      #
      # Every call site filters an **unaliased** `projections` row (the
      # single-row gate and the flat list both write `FROM projections`), so
      # the outer row's `meta->>'parent_id'` is referenced as
      # `projections.meta->>'parent_id'` — unambiguous inside the `EXISTS`
      # subqueries, which alias their own copy as `pcN`.
      #
      # Each level becomes one `EXISTS` subquery. A later hop resolves its row
      # id by reading the previous level's `meta->>'parent_id'` through a
      # scalar subquery, never a cross-`EXISTS` alias reference.
      #
      # Returns `{clauses, params}`. An empty clause list means the chain is
      # empty (no ancestors). Every ancestor level is required even without a
      # scope line, so a broken or tombstoned parent chain makes the row
      # unreachable.
      #
      # `include_deleted` drops the `deleted_at IS NULL` predicate on every
      # ancestor, so a tombstoned parent chain still resolves. The restore
      # preflight sets it — the ancestors of a restored child are themselves
      # tombstones. The ancestor's scope line still applies; only the
      # live-row predicate is relaxed.
      def self.parent_chain_scope_clauses(
        db : DB::Connection,
        domain : String,
        parent_types : Array(String),
        auth_context : AuthContext,
        start_idx : Int32,
        include_deleted : Bool = false,
        preload : MetadataPreload? = nil,
      ) : {Array(String), Array(::DB::Any)}
        return {[] of String, [] of ::DB::Any} if parent_types.empty?

        clauses = [] of String
        params = [] of ::DB::Any
        idx = start_idx

        # The SQL expression yielding the parent id the current hop must match.
        # The first hop reads the outer row; each later hop reads the previous
        # ancestor's `meta->>'parent_id'` via a scalar subquery.
        parent_id_expr = "projections.meta->>'parent_id'"

        # `parent_types` lists the chain root-first; walk it immediate-parent
        # first, so hop 0 matches the row's own `parent_id` against its
        # immediate parent doctype, hop 1 against that parent's parent, …
        parent_types.reverse.each_with_index do |parent_type, level|
          alias_name = "pc#{level}"
          level_idx = idx
          # This hop's domain/doctype placeholders — reused by the next hop's
          # scalar subquery, which resolves this ancestor's row.
          hop_domain_idx = level_idx
          hop_doctype_idx = level_idx + 1

          sub_clauses = [
            "#{alias_name}.domain = $#{hop_domain_idx}",
            "#{alias_name}.doc_type = $#{hop_doctype_idx}",
          ]
          sub_clauses << "#{alias_name}.deleted_at IS NULL" unless include_deleted
          sub_clauses << "#{alias_name}.id = (#{parent_id_expr})"
          params << domain
          params << parent_type
          level_idx += 2

          gate = dispatch_action("read", domain, parent_type, auth_context)
          return {["1=0"], [] of ::DB::Any} if gate.denied?

          if gate.scoped?
            scope_context, context_results, definition =
              load_scope_inputs(db, domain, parent_type, auth_context, preload: preload)
            scope_sql, scope_params =
              build_permission_scope_clauses(gate.permissions, scope_context, context_results, definition, start_idx: level_idx)
            # The permission clauses are OR-ed across permissions (the same
            # grouping `row_authorized?` applies). Concatenating them would
            # AND the alternatives, so an ancestor with two scoped read lines
            # would have to satisfy both. A pruned tombstone fails the
            # content-based scope closed.
            unless scope_sql.empty?
              guard = include_deleted ? pruned_tombstone_guard(alias_name) : nil
              sub_clauses << guarded_scope_group(scope_sql, guard)
            end
            params.concat(scope_params)
            level_idx += scope_params.size
          end

          clauses << "EXISTS (SELECT 1 FROM projections #{alias_name} WHERE #{sub_clauses.join(" AND ")})"
          idx = level_idx

          # The next hop resolves its parent id from this ancestor's row.
          parent_id_expr = "(SELECT #{alias_name}.meta->>'parent_id' FROM projections #{alias_name} WHERE #{alias_name}.domain = $#{hop_domain_idx} AND #{alias_name}.doc_type = $#{hop_doctype_idx} AND #{alias_name}.id = (#{parent_id_expr}))"
        end

        {clauses, params}
      end
    end
  end
end
