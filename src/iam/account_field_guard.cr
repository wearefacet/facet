# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../error"
require "../rbac/auth_context"

module Facet
  module IAM
    # Guard for the `iam.Account` security-control fields that only the
    # dedicated credential routes may change:
    #
    # - `mfa_enabled` — owned by the MFA routes (setup/verify/disable,
    #   confirmation-gated).
    # - `service_account` — set at provisioning under the system actor and
    #   never a runtime document edit.
    # - `federated_identities` — written only by the inbound OIDC flow.
    # - `must_change_pw` — owned by the credential flows (invite temporary
    #   password sets it, change-password clears it). It gates the login
    #   bootstrap, so a delegated account editor must not flip it through a
    #   generic document write.
    #
    # `status` and `roles` stay editable by privileged callers (account
    # suspension, RBAC role assignment) and remain governed by
    # `RoleAuthority.authorize_account`'s ceiling. Every trusted writer of the
    # protected fields runs under `AuthContext.system` and bypasses this guard.
    module AccountFieldGuard
      PROTECTED_FIELDS = Set{
        "mfa_enabled",
        "service_account",
        "federated_identities",
        "must_change_pw",
      }

      # Refuses a non-system caller whose raw create body or update patch
      # carries any protected field, including an explicit JSON null.
      def self.validate(
        patch : JSON::Any,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.system?
        hash = patch.as_h?
        return nil unless hash

        validate_fields(hash.keys)
      end

      # Refuses a non-system caller when any protected field differs between
      # `current` and `restored`. Rollback and restore persist a snapshot
      # without going through `Document::Update`, so they run this comparison
      # before persisting the transition.
      def self.validate_change(
        current : JSON::Any,
        restored : JSON::Any,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.system?

        current_hash = current.as_h? || {} of String => JSON::Any
        restored_hash = restored.as_h? || {} of String => JSON::Any
        changed = PROTECTED_FIELDS.select do |field|
          current_hash[field]? != restored_hash[field]?
        end
        validate_fields(changed)
      end

      private def self.validate_fields(fields : Enumerable(String)) : Facet::ServiceError?
        errors = [] of ValidationError
        fields.each do |field|
          next unless PROTECTED_FIELDS.includes?(field)
          errors << ValidationError.new(
            field: field,
            message: "#{field} is a security-control field on iam.Account and cannot be modified through a document write",
            code: "protected_field",
          )
        end
        return nil if errors.empty?

        Facet::ServiceError.new(422, "Protected account field cannot be modified", details: errors)
      end
    end
  end
end
