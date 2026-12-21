# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../error"
require "../rbac"
require "../document/row_access"

module Facet
  module Audit
    # Resolves the restore target for a deleted (tombstoned) document.
    #
    # Per AGENTS.md (Database → shared): restoring a deleted document means
    # rolling back to the mutation immediately before the delete — the replay
    # skips the delete (its no-op passthrough) and the resulting snapshot
    # restores the live content. This service is the pure-read half of that
    # workflow: it finds the mutation id to roll back to. The write half is
    # `Audit::Rollback`, which owns the RBAC gate and the audit trail entry.
    #
    # A prior restore snapshot is a valid target: delete → restore (snapshot)
    # → delete again resolves to the earlier snapshot, which replays like any
    # other snapshot. Iterative delete/restore loops stay reachable.
    module Restore
      # Returns the id of the mutation immediately preceding the target
      # document's most recent `delete` mutation, or a `ServiceError`:
      #
      # - `404` — no mutations exist for the document.
      # - `409` — the document is live (its most recent mutation is not a
      #   `delete`). Restoring is a no-op-by-rejection: the restore endpoint
      #   surfaces this as `409 Conflict` per its idempotency contract.
      # - `422` — a `delete` exists but no mutation precedes it. Unreachable
      #   through the normal mutation flow (a delete always follows a create)
      #   but guarded against a degenerate history.
      # Returns the mutation immediately before `before_idx` for the
      # document — `{id, idx}` of the closest lower mutation — or `nil`
      # when `before_idx` is the document's first mutation. Shared by the
      # restore resolution and the rollback replay-target resolution.
      def self.preceding_mutation(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        before_idx : Int32,
      ) : NamedTuple(id: String, idx: Int32)?
        db.query_one?("SELECT id, idx FROM mutations WHERE domain = $1 AND doc_type = $2 AND doc_id = $3 AND idx < $4 ORDER BY idx DESC LIMIT 1", domain, doc_type, doc_id, before_idx) do |rs|
          {id: rs.read(String), idx: rs.read(Int32)}
        end
      end

      # Authorizes a restore target before mutation history is read.
      #
      # The order is:
      # 1. Class gate: no `update` permission on the doctype gives `403`.
      # 2. Lock the any-state projection chain, root first. A missing target
      #    gives `404`; a lock retry exhaustion keeps its `409`.
      # 3. Restore authorization: scope, relation, and existence, with
      #    tombstones included. A denial gives the same `404` as a missing row.
      #
      # Returns `nil` when the caller may restore the target. The chain locks
      # stay held until the surrounding transaction ends.
      def self.preflight(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        if RBAC::WriteEnforcer.action_denied?("update", domain, doc_type, auth_context)
          return Facet::ServiceError.new(403, "restore refused: your role cannot write the target document")
        end

        locked = Facet::Document::RowAccess.lock_chain(db, domain, doc_type, doc_id)
        return locked if locked.is_a?(Facet::ServiceError)
        chain = locked.as(Facet::Document::RowAccess::Chain)
        return not_found_error if chain.target.nil?

        unless RBAC::WriteEnforcer.authorize_restore(db, domain, doc_type, doc_id, auth_context)
          return not_found_error
        end

        nil
      end

      private def self.not_found_error : Facet::ServiceError
        Facet::ServiceError.new(404, "Not found")
      end

      def self.resolve_target(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : String | Facet::ServiceError
        latest = db.query_one?(
          "SELECT idx, action FROM mutations WHERE domain = $1 AND doc_type = $2 AND doc_id = $3 ORDER BY idx DESC LIMIT 1",
          domain, doc_type, doc_id
        ) do |rs|
          {idx: rs.read(Int32), action: rs.read(String)}
        end
        return Facet::ServiceError.new(404, "No mutation history for document #{domain}.#{doc_type}.#{doc_id}") if latest.nil?
        return Facet::ServiceError.new(409, "Document is not deleted") unless latest[:action] == "delete"

        # The mutation immediately before the delete, by the per-document
        # monotonic `idx`. When the delete is the create's direct successor,
        # this resolves to the `create` itself — rolling back to it replays
        # the create and skips the delete, restoring the create content.
        if row = preceding_mutation(db, domain, doc_type, doc_id, latest[:idx])
          row[:id]
        else
          Facet::ServiceError.new(422, "Delete mutation has no preceding mutation; nothing to restore")
        end
      end
    end
  end
end
