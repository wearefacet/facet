# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../rbac/auth_context"
require "../rbac/app_scope"
require "../rbac/grant_resolver"
require "./helpers"
require "./api_key"
require "./roles"

module Facet
  module IAM
    # Revalidates a stored caller identity against live state before it is
    # used again. Shared by execution-time background-job context rebuilds,
    # single-use capability consumption, browser-session refresh, and
    # access-token authentication.
    #
    # Every stored identity is checked against the live projections and
    # credential rows: the account must exist and be active, the role must
    # still be assigned to the account and present, an app grant must still
    # resolve, and a referenced API key must still be live. A failure raises
    # `Invalid`, which jobs turn into a terminal failure, capability
    # consumers into a refusal, and token paths into a fail-closed refusal.
    module LivePrincipal
      # Raised when a stored identity no longer names a live principal.
      class Invalid < Exception
      end

      # Rebuilds an execution-time `AuthContext` for a real caller. `role_id`
      # is the qualified `iam.Roles` projection id.
      def self.auth_context!(
        db : DB::Connection,
        account_id : String,
        role_id : String,
        app_id : String?,
        api_key_id : String?,
      ) : ::Facet::RBAC::AuthContext
        if app_id
          app_scoped_context!(db, account_id, role_id, app_id, api_key_id)
        elsif api_key_id
          api_key_context!(db, account_id, role_id, api_key_id)
        else
          role_context!(db, account_id, role_id)
        end
      end

      # Nilable browser-session / access-token variant. The role must be
      # assigned to the account, or be the seeded anonymous fallback for a
      # roleless account (B-120). Returns `nil` on any failed check.
      def self.session_context(
        db : DB::Connection,
        account_id : String,
        role_id : String,
      ) : ::Facet::RBAC::AuthContext?
        session_context!(db, account_id, role_id)
      rescue Invalid
        nil
      end

      # Browser-session / access-token context, raising `Invalid` on any
      # failed check. Unlike `role_context!`, the seeded anonymous role is
      # admitted as the fallback for a roleless account (B-120).
      def self.session_context!(
        db : DB::Connection,
        account_id : String,
        role_id : String,
      ) : ::Facet::RBAC::AuthContext
        account = live_account!(db, account_id)
        ensure_role_assigned!(account, account_id, role_id, allow_anonymous_fallback: true)
        active_role = active_role!(db, role_id)
        ::Facet::RBAC::AuthContext.authenticated(account_id, active_role)
      end

      # Nilable account-and-role variant for capability consumption. Returns
      # `nil` when any liveness check fails.
      def self.role_context(
        db : DB::Connection,
        account_id : String,
        role_id : String,
      ) : ::Facet::RBAC::AuthContext?
        role_context!(db, account_id, role_id)
      rescue Invalid
        nil
      end

      # Account-and-role context, raising `Invalid` on any failed check.
      def self.role_context!(
        db : DB::Connection,
        account_id : String,
        role_id : String,
      ) : ::Facet::RBAC::AuthContext
        account = live_account!(db, account_id)
        ensure_role_assigned!(account, account_id, role_id)
        active_role = active_role!(db, role_id)
        ::Facet::RBAC::AuthContext.authenticated(account_id, active_role)
      end

      private def self.api_key_context!(
        db : DB::Connection,
        account_id : String,
        role_id : String,
        api_key_id : String,
      ) : ::Facet::RBAC::AuthContext
        verified = live_api_key!(db, api_key_id)
        unless verified.account_id == account_id &&
               verified.role_id == role_id &&
               verified.app_id.nil?
          raise Invalid.new("API key #{api_key_id} is no longer valid")
        end

        active_role = ::Facet::RBAC::ActiveRole.from_projection_content(verified.role_content)
        ::Facet::RBAC::AuthContext.api_key(account_id, active_role, api_key_id)
      end

      private def self.app_scoped_context!(
        db : DB::Connection,
        account_id : String,
        role_id : String,
        app_id : String,
        api_key_id : String?,
      ) : ::Facet::RBAC::AuthContext
        if api_key_id
          verified = live_api_key!(db, api_key_id)
          unless verified.account_id == account_id &&
                 verified.role_id == role_id &&
                 verified.app_id == app_id
            raise Invalid.new("API key #{api_key_id} is no longer valid")
          end
          app_content = verified.app_content ||
                        raise Invalid.new("API key #{api_key_id} is no longer valid")
          build_app_context(account_id, app_id, api_key_id, verified.role_content, app_content)
        else
          account = live_account!(db, account_id)
          ensure_role_assigned!(account, account_id, role_id)
          role_content = role_content!(db, role_id)
          app_content = live_app_content!(db, app_id)
          build_app_context(account_id, app_id, nil, role_content, app_content)
        end
      end

      private def self.build_app_context(
        account_id : String,
        app_id : String,
        api_key_id : String?,
        role_content : JSON::Any,
        app_content : JSON::Any,
      ) : ::Facet::RBAC::AuthContext
        active_role = ::Facet::RBAC::ActiveRole.from_projection_content(role_content)
        app_scope = ::Facet::RBAC::AppScope.from_content(app_id, app_content)
        unless ::Facet::RBAC::GrantResolver.role_usable?(app_scope, active_role)
          raise Invalid.new("app grant for #{app_id} no longer resolvable")
        end

        effective = ::Facet::RBAC::GrantResolver.resolve(app_scope, active_role)
        if effective.empty?
          raise Invalid.new("app grant for #{app_id} no longer resolvable")
        end

        ::Facet::RBAC::AuthContext.app_scoped(account_id, active_role, effective, app_id, api_key_id)
      end

      # Loads a live account row and requires `status == "active"`.
      def self.live_account!(db : DB::Connection, account_id : String) : Helpers::AccountRow
        account = Helpers.find_account_by_id(db, account_id)
        raise Invalid.new("account #{account_id} no longer exists") unless account
        ensure_account_active!(account)
        account
      end

      # Requires an already loaded account row to be `active`. Pending,
      # suspended, and disabled accounts are not live principals.
      def self.ensure_account_active!(account : Helpers::AccountRow) : Nil
        return if account[:status] == "active"
        raise Invalid.new("account #{account[:id]} is not active")
      end

      # Requires `role_id` to be assigned to the account. The seeded anonymous
      # role is admitted only when `allow_anonymous_fallback` is true and the
      # account holds no roles (B-120).
      def self.ensure_role_assigned!(
        account : Helpers::AccountRow,
        account_id : String,
        role_id : String,
        *,
        allow_anonymous_fallback : Bool = false,
      ) : Nil
        return if account[:roles].includes?(role_id)
        if allow_anonymous_fallback && role_id == ANONYMOUS_ROLE_ID && account[:roles].empty?
          return
        end
        raise Invalid.new("role #{role_id} is no longer assigned to account #{account_id}")
      end

      # Loads a live role projection, raising `Invalid` when absent/deleted.
      def self.role_content!(db : DB::Connection, role_id : String) : JSON::Any
        content = Helpers.find_role_content(db, role_id)
        raise Invalid.new("role #{role_id} no longer exists") unless content
        content
      end

      private def self.active_role!(db : DB::Connection, role_id : String) : ::Facet::RBAC::ActiveRole
        ::Facet::RBAC::ActiveRole.from_projection_content(role_content!(db, role_id))
      end

      private def self.live_api_key!(db : DB::Connection, api_key_id : String) : ApiKey::Verified
        verified = ApiKey.verify_id(db, api_key_id)
        raise Invalid.new("API key #{api_key_id} is no longer valid") unless verified
        verified
      end

      private def self.live_app_content!(db : DB::Connection, app_id : String) : JSON::Any
        content = db.query_one?(
          "SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' AND id = $1 AND deleted_at IS NULL",
          app_id,
          as: JSON::Any,
        )
        status = content.try(&.as_h["status"]?.try(&.as_s?))
        unless content && status == "active"
          raise Invalid.new("app grant for #{app_id} no longer resolvable")
        end
        content
      end
    end
  end
end
