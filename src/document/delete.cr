# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "opentelemetry"
require "../database"
require "../mutation/client"
require "../doctype"
require "../doctype/doctype_definition"
require "./script_context"
require "./recompute"
require "./row_access"
require "./relation_resolver"
require "../iam/helpers"
require "../rbac"
require "../event"
require "../error"

module Facet
  module Document
    # Service for soft-deleting a document.
    #
    # Inserts a `delete` mutation, which causes the PL/pgSQL trigger to
    # set the `deleted_at` tombstone on the corresponding projection.
    module Delete
      record Result,
        mutation_id : String

      # Soft-deletes a document.
      #
      # Requires an `auth_context` for RBAC authorization.
      # Returns `Result` on success, `Error` on failure.
      def self.call(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext = RBAC::AuthContext.system,
        cause : Mutation::Cause? = nil,
        provenance : Mutation::Provenance? = nil,
        actioner_id : String? = nil,
        reentrant : Bool = false,
        skip_authorization : Bool = false,
        authorize_path : Array(String)? = nil,
      ) : Result | Facet::ServiceError
        Facet::Telemetry.trace "document.delete" do |span|
          span["domain"] = domain
          span["doc_type"] = doc_type
          span["doc_id"] = doc_id

          # Default to the auth context's account id; allow an explicit
          # override so a system-authorized mutation (e.g. a Lua `document.*`
          # call driven by a user action) can still be attributed to the
          # original caller in the audit log.
          actioner_id = actioner_id || auth_context.account_id
          prov = provenance || Mutation::Provenance.from(auth_context)

          # The mutation ULID is minted before the delete hook runs so the
          # hook's Lua `document.*` writes can stamp it as their
          # `cause.parent`. Cascade children get kind `cascade` with
          # `parent` bound to this mutation id.
          mut_id = Util::ScriptHelpers.ulid
          resolved_cause = (cause || Mutation::Cause.root(Mutation::CauseKind::Request)).resolve(mut_id)

          # The delete critical section runs inside one transaction: the
          # target row is locked before authorization, preflight, the Lua
          # delete hook, and persistence, and the lock stays held through
          # commit. The pre-lock definition lookup keeps the `Unknown doctype`
          # 404; everything else waits for the row lock.
          outcome = Database.with_transaction(db, ignore_if_set: true) do |txn|
            run_locked_delete(
              txn, span, domain, doc_type, doc_id, auth_context,
              actioner_id, cause, prov, resolved_cause, mut_id, reentrant,
              skip_authorization, authorize_path,
            )
          end
          if outcome.is_a?(Facet::ServiceError)
            return Telemetry.record_error(span, outcome)
          end

          span["cascaded_deletes"] = outcome.child_mut_ids.size.to_s
          span["mutation_id"] = outcome.mutation_id

          Event::Publisher.enqueue(
            domain: domain, doc_type: doc_type, doc_id: doc_id,
            event: "deleted", mutation_id: outcome.mutation_id, actioner_id: actioner_id,
            cause: resolved_cause.to_json_any, reentrant: reentrant,
          )

          # Aggregate push: a direct delete of a child also emits one
          # `child_changed` frame keyed to the parent. Cascade children are
          # suppressed — the parent's own `deleted` frame covers the
          # teardown.
          enqueue_child_changed_delete(db, domain, doc_type, doc_id, outcome.projection,
            outcome.mutation_id, actioner_id, resolved_cause, reentrant)

          # Parent recompute: a deleted composition child is a mutation of
          # that child — the parent's relationship-named fields re-run and
          # see the tombstone excluded. A recompute-caused driving write
          # skips the walk (the loop guard).
          if recompute_error = Recompute.after_child_mutation(db, domain, doc_type, doc_id, outcome.mutation_id, resolved_cause, prov, actioner_id)
            return Telemetry.record_error(span, recompute_error)
          end

          # Drain the delete hook's notification queue now that the
          # mutation (and its cascades) persisted. `doc_ref = nil` entries
          # resolve to the deleted document.
          Notification::Queue.drain(db, outcome.pending, domain, doc_type, doc_id)

          Result.new(mutation_id: outcome.mutation_id)
        end
      end

      # ── Private helpers ──────────────────────────────────────────

      # Completed locked delete: the parent mutation id, its cascade ids,
      # the pre-delete projection (for parent fan-out), and the hook's
      # pending notifications.
      private record LockedDelete,
        mutation_id : String,
        child_mut_ids : Array(String),
        projection : Mutation::Client::Projection,
        pending : Array(Notification::Pending)

      # Runs the locked delete critical section: row lock, then
      # authorization, preflight, Lua hook, and persistence. The caller
      # holds the transaction, so the row lock stays held until commit.
      private def self.run_locked_delete(
        txn : DB::Connection,
        span : OpenTelemetry::API::Span,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        actioner_id : String,
        cause : Mutation::Cause?,
        prov : Mutation::Provenance,
        resolved_cause : Mutation::Cause,
        mut_id : String,
        reentrant : Bool,
        skip_authorization : Bool,
        authorize_path : Array(String)?,
      ) : LockedDelete | Facet::ServiceError
        defn = Doctype::DefinitionStore.fetch!(txn, "#{domain}.#{doc_type}")
        return defn if defn.is_a?(Facet::ServiceError)

        unless RowAccess.lock_with_chain(txn, domain, doc_type, doc_id)
          return Facet::ServiceError.new(404, "Document #{domain}.#{doc_type}##{doc_id} not found")
        end

        # 0. Authorize the delete. `skip_authorization` is set by callers
        # that have ALREADY enforced an equivalent (or stronger) gate at a
        # higher layer — today only the nested per-document sidecar route,
        # which runs the host read gate plus the nested sidecar delete grant.
        # `authorize_path` overrides the gate path — the composition path
        # on nested child routes, the bare path on flat routes.
        if err = authorize_delete(txn, domain, doc_type, doc_id, auth_context, skip_authorization, authorize_path)
          return err
        end

        # 0.5–2a. Preflight guards: the Domain-deletion refusal, the
        # projection fetch with its deleted check, and the role-authority
        # boundary. Returns the projection or the error to surface.
        preflight = delete_preflight(txn, span, domain, doc_type, doc_id, auth_context)
        return preflight if preflight.is_a?(Facet::ServiceError)
        proj = preflight

        # 3. Run the Lua delete lifecycle hook (validate before delete)
        pending = [] of Notification::Pending
        if defn.script?
          script_errors = [] of ValidationError
          delete_ctx = nil
          begin
            ScriptContext::Delete.new(defn.script.as(String), proj.content, actioner_id, db: txn, domain: domain, doc_type: doc_type, doc_id: doc_id, cause: resolved_cause.child_of(mut_id), provenance: prov, auth_context: auth_context, rbac_doctype_path: authorize_path) do |ctx|
              delete_ctx = ctx
              script_errors = ctx.run
              pending = ctx.notification_queue
            end
          rescue ex : ScriptContext::Error
            # A `document.*` helper refused a nested write: surface the
            # recorded ServiceError with its native status (B-30). A
            # script bug with no recorded refusal becomes a 422 carrying
            # the Lua error message (B-131).
            return ScriptContext.refusal_or_script_error(delete_ctx, ex)
          end
          unless script_errors.empty?
            return Facet::ServiceError.new(422, "Script validation failed", details: script_errors)
          end
        end

        # 4. Insert the delete mutation. The outer transaction holds the
        # locked row, the mutation insert, cascades, and projection trigger.
        persisted = persist_delete(
          txn, domain, doc_type, doc_id, defn, actioner_id, auth_context,
          cause, prov, resolved_cause, mut_id, reentrant,
        )
        return persisted if persisted.is_a?(Facet::ServiceError)
        this_mut_id, child_mut_ids = persisted
        LockedDelete.new(
          mutation_id: this_mut_id,
          child_mut_ids: child_mut_ids,
          projection: proj,
          pending: pending,
        )
      end

      # Transactional delete body: authoritative template check, cascade
      # preflight, parent tombstone, and cascade execution. Returns the parent
      # mutation id and the cascade mutation ids, or the preflight refusal.
      private def self.persist_delete(
        txn : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        defn : Doctype::DoctypeDefinition,
        actioner_id : String,
        auth_context : RBAC::AuthContext,
        cause : Mutation::Cause?,
        provenance : Mutation::Provenance,
        resolved_cause : Mutation::Cause,
        mut_id : String,
        reentrant : Bool,
      ) : {String, Array(String)} | Facet::ServiceError
        # Authoritative template-reference check under the shared lock.
        # The preflight check is a fast path, but a concurrent
        # composition can add a reference between it and this write.
        if conflict = authorize_template_delete(txn, domain, doc_type, doc_id)
          return conflict
        end

        # Preflight the complete cascade set before any write. Every owned
        # child is authorized with the delete enforcer (row scope and app
        # grant included); one denial aborts the whole delete.
        cascade_targets = collect_cascade_delete_targets(
          txn, domain, defn, doc_id, resolved_cause, auth_context,
        )
        return cascade_targets if cascade_targets.is_a?(Facet::ServiceError)

        this_mut_id = Mutation::Client.delete(
          txn,
          domain,
          doc_type,
          doc_id,
          actioner_id: actioner_id,
          provenance: provenance,
          cause: cause,
          mutation_id: mut_id,
        )

        # Drop the document's `artifact_references` rows so a tombstoned
        # document stops holding artifact bytes alive through this
        # projection. A rollback replay repopulates on the snapshot
        # content.
        ArtifactRefs.clear_guc(txn, domain, doc_id)

        # Cascade-delete child documents (composition tree). Children are
        # linked via meta->>'parent_id' and live in the same domain as the
        # parent. Each cascade entry mirrors the parent's delete semantics
        # (including `reentrant`) so children are tombstoned recursively.
        this_child_mut_ids = execute_cascade_delete(
          txn, cascade_targets, actioner_id, provenance, reentrant,
        )
        {this_mut_id, this_child_mut_ids}
      end

      # The authoritative template-reference guard, run inside the delete
      # transaction. Takes the template row lock first (matching the template
      # update path) so the advisory lock never inverts against it, then the
      # shared template lock, then re-checks the references. Returns the
      # `409` when a role still references the template, else `nil`.
      private def self.authorize_template_delete(
        txn : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Facet::ServiceError?
        return nil unless {domain, doc_type} == {"iam", "RoleTemplate"}
        template_name = RBAC::RoleComposition.template_name(doc_id)
        txn.exec(
          "SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE",
          domain, doc_type, doc_id,
        )
        RBAC::RoleComposition.lock_template(txn, template_name)
        RBAC::RoleComposition.template_delete_conflict(txn, template_name)
      end

      # Preflight guards for a delete (see `run_locked_delete`): the
      # Domain-deletion refusal, the projection fetch with its deleted
      # check, and the role-authority boundary for the IAM doctypes — a
      # caller whose level sits below the account's current ceiling (or the
      # role's current level) cannot delete it. The boundary is independent
      # of route-level `skip_authorization`; only the System principal
      # bypasses it.
      private def self.delete_preflight(
        db : DB::Connection,
        span : OpenTelemetry::API::Span,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
      ) : Mutation::Client::Projection | Facet::ServiceError
        if domain_delete_refusal?(domain, doc_type)
          return Facet::ServiceError.new(
            422,
            "core.Domain documents cannot be deleted directly — " \
            "use POST /Api/core/Domain/:id/drop"
          )
        end

        proj_result = Mutation::Client.fetch_projection_or_404(db, domain, doc_type, doc_id, "Document #{domain}.#{doc_type}##{doc_id} not found")
        return proj_result if proj_result.is_a?(Facet::ServiceError)
        proj = proj_result.as(Mutation::Client::Projection)

        return Facet::ServiceError.new(410, "Document #{domain}.#{doc_type}##{doc_id} was already deleted") if proj.deleted_at

        error = RBAC::RoleAuthority.authorize_transition(db, "delete", domain, doc_type, proj.content, nil, auth_context)
        return error if error

        # A referenced role template cannot be deleted directly — the client
        # resolves it first (detach every role, or remove the ref and
        # re-merge). See `doc/backend/rbac.md` → Deletion. This is the fast
        # path; the authoritative check runs under the template lock inside
        # the delete transaction.
        if {domain, doc_type} == {"iam", "RoleTemplate"}
          if conflict = RBAC::RoleComposition.template_delete_conflict(db, RBAC::RoleComposition.template_name(doc_id))
            return conflict
          end
        end

        proj
      end

      # Enqueues the aggregate child_changed frame after a delete
      # persisted. Fires only when the deleted document carried
      # `meta.parent_id`; the helper suppresses cascade-kind causes.
      private def self.enqueue_child_changed_delete(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        proj : Mutation::Client::Projection,
        mut_id : String,
        actioner_id : String,
        resolved_cause : Mutation::Cause,
        reentrant : Bool,
      ) : Nil
        parent_id = proj.meta["parent_id"]?.try(&.as_s?)
        return unless parent_id

        Event::Publisher.enqueue_child_changed(
          db, domain, doc_type, doc_id,
          parent_doc_id: parent_id, action: "deleted",
          mutation_id: mut_id, actioner_id: actioner_id,
          cause: resolved_cause, reentrant: reentrant,
        )
      end

      # True when the delete targets a `core.Domain` document — refused in
      # `call` before any other work (see the 0.5 step there).
      private def self.domain_delete_refusal?(domain : String, doc_type : String) : Bool
        domain == "core" && doc_type == "Domain"
      end

      # Step-0 delete gate. Returns `nil` when the caller is authorized, or
      # the denial error otherwise: a class-level denial — no delete
      # permission on the doctype at all — answers `403`; a scoped caller
      # whose row check fails answers `404`, so an inaccessible document
      # is indistinguishable from a missing one. `skip_authorization`
      # bypasses the enforcer for callers that already enforced a stronger
      # gate. `authorize_path` overrides the gate path — the composition
      # path on nested child routes, the bare path on flat routes.
      private def self.authorize_delete(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        skip_authorization : Bool,
        authorize_path : Array(String)? = nil,
      ) : Facet::ServiceError?
        return nil if skip_authorization

        # The app-grant ceiling applies to every required level of a
        # composition path, not only to the full path prefix. Preserve the
        # metadata carve-outs (their gate is not document-plane).
        if path = authorize_path
          unless RelationResolver.metadata_carveout_path?(domain, path)
            path.each do |level|
              unless auth_context.app_grant_permits?("delete", domain, [level])
                IAM::Helpers.write_layer1_denial(db, auth_context, "delete", domain, path)
                return Facet::ServiceError.new(403, "Forbidden")
              end
            end
          end
        end

        # Class-level denial first — no row state is read for a caller the
        # gate denies outright.
        if RBAC::WriteEnforcer.action_denied?("delete", domain, doc_type, auth_context, authorize_path)
          IAM::Helpers.write_layer1_denial(db, auth_context, "delete", domain, authorize_path || [doc_type])
          return Facet::ServiceError.new(403, "Forbidden")
        end

        authorized = RBAC::WriteEnforcer.authorize_delete(db, domain, doc_type, doc_id, auth_context, authorize_path)
        authorized ||= RBAC::WriteEnforcer.authorize_delete_tombstone(db, domain, doc_type, doc_id, auth_context, authorize_path)
        return nil if authorized

        IAM::Helpers.write_layer1_denial(db, auth_context, "delete", domain, authorize_path || [doc_type])
        Facet::ServiceError.new(404, "Document #{doc_id} not found")
      end

      # ── Cascade ──────────────────────────────────────────────────

      # One authorized owned child the cascade will tombstone.
      private record CascadeTarget,
        domain : String,
        doc_type : String,
        doc_id : String,
        cause : Mutation::Cause

      # Builds the complete cascade plan in depth-first post-order and
      # authorizes every owned child with the delete enforcer before any
      # write. Returns the plan, or the first denial as a `403`/`404`.
      #
      # Only children whose own doctype declares `member_of` equal to the
      # parent's doctype are cascaded. A `children:` entry alone is a nested
      # routing rule, not ownership — routable associates (e.g. a Deal listed
      # under a Prospect) survive parent deletion. True ownership requires the
      # child doctype to declare `member_of: <parent doctype>`, which is the
      # single source of truth for the composition link.
      #
      # Owned children are looked up by `meta->>'parent_id'` in the same
      # domain as the parent. Every child tombstone is stamped with a
      # `cascade` cause: `parent` is the delete mutation of its direct
      # parent, `trace` is inherited from the root delete, so the whole
      # composition subtree groups under one causal cluster.
      private def self.collect_cascade_delete_targets(
        db : DB::Connection,
        parent_domain : String,
        parent_defn : Doctype::DoctypeDefinition,
        parent_id : String,
        parent_cause : Mutation::Cause,
        auth_context : RBAC::AuthContext,
      ) : Array(CascadeTarget) | Facet::ServiceError
        targets = [] of CascadeTarget
        return targets if parent_defn.children.empty?

        parent_doctype = parent_defn.doctype

        parent_defn.children.each_value do |child_def|
          child_doctype = child_def.doctype
          child_defn = Doctype::DefinitionStore.fetch(db, "#{parent_domain}.#{child_doctype}")
          next unless child_defn && child_defn.member_of == parent_doctype

          Mutation::Client.owned_child_ids(db, parent_domain, child_doctype, parent_id).each do |child_id|
            # Use the direct delete gate with the definition path for class
            # and app grants. Its row query verifies the stored parent chain.
            path = RBAC::EnforcerSupport.parent_chain(db, parent_domain, child_doctype) + [child_doctype]
            if err = authorize_delete(db, parent_domain, child_doctype, child_id, auth_context, false, path)
              return err
            end

            child_cause = cascade_child_cause(parent_domain, parent_doctype, parent_id, parent_cause)
            nested = collect_cascade_delete_targets(
              db, parent_domain, child_defn, child_id, child_cause, auth_context,
            )
            return nested if nested.is_a?(Facet::ServiceError)
            targets.concat(nested)

            targets << CascadeTarget.new(
              domain: parent_domain, doc_type: child_doctype, doc_id: child_id, cause: child_cause,
            )
          end
        end

        targets
      end

      private def self.cascade_child_cause(
        domain : String,
        parent_doctype : String,
        parent_id : String,
        parent_cause : Mutation::Cause,
      ) : Mutation::Cause
        Mutation::Cause.new(
          kind: Mutation::CauseKind::Cascade,
          source: "#{domain}.#{parent_doctype}:#{parent_id}",
          parent: parent_cause.trace,
          trace: parent_cause.trace,
        )
      end

      # Tombstones every preflighted cascade target via `Mutation::Client.delete`
      # so the same projection trigger and event semantics apply as for a
      # direct delete. `reentrant` mirrors the parent's flag onto every
      # cascade event so a hook-driven delete gates its whole subtree.
      private def self.execute_cascade_delete(
        db : DB::Connection,
        targets : Array(CascadeTarget),
        actioner_id : String,
        provenance : Mutation::Provenance,
        reentrant : Bool,
      ) : Array(String)
        targets.map do |target|
          child_mut = Mutation::Client.delete(
            db, target.domain, target.doc_type, target.doc_id,
            actioner_id: actioner_id, provenance: provenance, cause: target.cause,
          )

          Event::Publisher.enqueue(
            domain: target.domain, doc_type: target.doc_type, doc_id: target.doc_id,
            event: "deleted", mutation_id: child_mut, actioner_id: actioner_id,
            cause: target.cause.to_json_any, reentrant: reentrant,
          )
          child_mut
        end
      end
    end
  end
end
