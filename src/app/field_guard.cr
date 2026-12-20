# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../error"
require "../rbac/auth_context"

module Facet
  module App
    # Operator-only field and row guard for app-scoped `app.App` writes.
    #
    # An app-scoped caller (an app token or app-owned API key) holds
    # `create` and/or `update` on `app.App`. The Lua hooks reject writes to
    # these fields for an app-scoped actor, but JSON Merge Patch `null`
    # values map to Lua `nil` and disappear from `ctx.patch`, and the create
    # hook sees post-default values. This Crystal-side check reads the raw
    # caller keys, so an explicit `null` is rejected too, and it runs before
    # type/reference validation so the caller cannot probe field contracts
    # through the protected fields. The same guard also binds an app-scoped
    # caller to its own app row on update, deploy, and rollback.
    #
    # Operators (session callers, no `app_id`) and system writes keep full
    # edit rights.
    module FieldGuard
      PROTECTED_FIELDS = Set{
        "grants",
        "service_role_id",
        "service_account_id",
        "redirect_uris",
        "allowed_origins",
        "host",
        "active_deployment",
        "status",
        "client_type",
        "no_asset",
        "assistant_enabled",
        "assistant_prompt",
        "owner_id",
        "compatible_roles",
      }

      # Refuses an app-scoped caller when the raw create body or update
      # patch carries any protected field, including an explicit JSON null.
      def self.validate(
        patch : JSON::Any,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.app_id.nil?
        hash = patch.as_h?
        return nil unless hash

        validate_fields(hash.keys, auth_context)
      end

      # Refuses an app-scoped caller that targets an `app.App` row other than
      # its own. `auth_context.app_id` is the `app.App` projection id; compare
      # it directly to the target document id. Operators and system callers
      # carry no `app_id` and keep full access.
      def self.validate_ownership(
        doc_id : String,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        app_id = auth_context.app_id
        return nil if app_id.nil?
        return nil if app_id == doc_id

        Facet::ServiceError.new(403, "Forbidden")
      end

      # Refuses an app-scoped caller when any protected field differs
      # between `current` and `restored`. Rollback and restore write a
      # snapshot without going through `Document::Update`, so they run this
      # comparison before persisting the transition.
      def self.validate_change(
        current : JSON::Any,
        restored : JSON::Any,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.app_id.nil?

        current_hash = current.as_h? || {} of String => JSON::Any
        restored_hash = restored.as_h? || {} of String => JSON::Any
        changed = PROTECTED_FIELDS.select do |field|
          current_hash[field]? != restored_hash[field]?
        end
        validate_fields(changed, auth_context)
      end

      private def self.validate_fields(
        fields : Enumerable(String),
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        errors = [] of ValidationError
        fields.each do |field|
          next unless PROTECTED_FIELDS.includes?(field)
          errors << ValidationError.new(
            field: field,
            message: "#{field} cannot be modified by an app-scoped caller",
            code: "app_scoped_caller",
          )
        end
        return nil if errors.empty?

        Facet::ServiceError.new(422, "Script validation failed", details: errors)
      end
    end
  end
end
