# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../rbac/role_composition"
require "../mutation/provenance"

module Facet
  module Document
    # Propagates an `iam.RoleTemplate` write to every composed role that
    # references it.
    #
    # A template update runs in one transaction: the template mutation is
    # written, then every live role whose `template_refs` contains the
    # template is re-merged and written as an `iam.Roles` mutation with
    # `cause_parent` bound to the template mutation (shared `cause_trace`).
    # The normal `fanout:iam.Roles:*` eviction then runs per role, so
    # active sessions and app tokens pick up the change like any role edit.
    #
    # The re-merge is a normal `iam.Roles` write of the same
    # `template_refs`; `RBAC::RoleComposition.normalize` re-derives the
    # rights from the (already-updated) template content. The role-authority
    # boundary runs on each propagated write — a denial aborts the whole
    # transaction.
    module RoleTemplatePropagation
      # Re-merges and writes every composed role that references the
      # template. Returns the `ServiceError` when a propagated write is
      # refused, or `nil`.
      def self.call(
        db : DB::Connection,
        template_id : String,
        template_mutation_id : String,
        template_trace : String?,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        trace = template_trace || template_mutation_id
        template_name = RBAC::RoleComposition.template_name(template_id)

        RBAC::RoleComposition.referencing_roles(db, template_name).each do |role_id|
          refs = RBAC::RoleComposition.role_template_refs(db, role_id)
          next if refs.empty?

          cause = Mutation::Cause.new(
            kind: Mutation::CauseKind::Request,
            name: "role_template_propagation",
            source: template_id,
            parent: template_mutation_id,
            trace: trace,
          )
          patch = %({"template_refs": #{refs.to_json}})
          result = Update.call(db, "iam", "Roles", role_id, patch, auth_context, cause: cause)
          return result if result.is_a?(Facet::ServiceError)
        end
        nil
      end
    end
  end
end
