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
require "./access"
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
        expected_parents : Array(RowAccess::ParentRef)? = nil,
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

          # The access check, hook, mutation, events, recompute, and
          # notifications share one transaction and one lock lifetime.
          result = Database.with_transaction(db, ignore_if_set: true) do |txn|
            run_locked_delete(
              txn, span, domain, doc_type, doc_id, auth_context,
              actioner_id, cause, prov, resolved_cause, mut_id, reentrant,
              skip_authorization, authorize_path, expected_parents,
            )
          end
          if result.is_a?(Facet::ServiceError)
            return Telemetry.record_error(span, result)
          end

          span["mutation_id"] = result.mutation_id
          result
        end
      end

      # ── Private helpers ──────────────────────────────────────────

      # Runs the delete critical section. The caller holds the transaction,
      # so every chain lock stays held until commit.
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
        expected_parents : Array(RowAccess::ParentRef)?,
      ) : Result | Facet::ServiceError
        access = Access.delete(
          txn, domain, doc_type, doc_id, auth_context,
          authorize_path, expected_parents, skip_authorization,
        )
        return access if access.is_a?(Facet::ServiceError)
        doc_id = access.doc_id

        defn = Doctype::DefinitionStore.fetch!(txn, "#{domain}.#{doc_type}")
        return defn if defn.is_a?(Facet::ServiceError)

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
        span["cascaded_deletes"] = child_mut_ids.size.to_s

        Event::Publisher.enqueue(
          domain: domain, doc_type: doc_type, doc_id: doc_id,
          event: "deleted", mutation_id: this_mut_id, actioner_id: actioner_id,
          cause: resolved_cause.to_json_any, reentrant: reentrant,
          connection: txn,
        )
        enqueue_child_changed_delete(
          txn, domain, doc_type, doc_id, proj,
          this_mut_id, actioner_id, resolved_cause, reentrant,
        )

        if recompute_error = Recompute.after_child_mutation(
             txn, domain, doc_type, doc_id, this_mut_id, resolved_cause, prov, actioner_id
           )
          return recompute_error
        end

        Notification::Queue.drain(txn, pending, domain, doc_type, doc_id)
        Result.new(mutation_id: this_mut_id)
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
            access = Access.delete(db, parent_domain, child_doctype, child_id, auth_context, path)
            return access if access.is_a?(Facet::ServiceError)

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
            connection: db,
          )
          child_mut
        end
      end
    end
  end
end
