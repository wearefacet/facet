# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../error"
require "../rbac/auth_context"

module Facet
  module App
    # Operator-only field guard for app-scoped `app.App` updates.
    #
    # An app-scoped caller (an app token or app-owned API key) holds
    # `update` on `app.App`. The Lua update hook rejects writes to these
    # fields for an app-scoped actor, but JSON Merge Patch `null` values map
    # to Lua `nil` and disappear from `ctx.patch`. This Crystal-side check
    # reads the raw patch keys, so an explicit `null` is rejected too, and it
    # runs before type/reference validation so the caller cannot probe field
    # contracts through the protected fields.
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
      }

      def self.validate(
        patch : JSON::Any,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.app_id.nil?
        hash = patch.as_h?
        return nil unless hash

        errors = [] of ValidationError
        hash.each_key do |field|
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
