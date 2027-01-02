# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../error"
require "../document/create"
require "../rbac/auth_context"
require "../rbac/role_authority"
require "../util/script_helpers"
require "./api_key"
require "./helpers"

module Facet
  module IAM
    # Standalone service accounts and operator-managed API keys.
    #
    # A standalone service account is an `iam.Account` with
    # `service_account: true`. It cannot sign in, so an operator creates it
    # and issues its keys from the account page. The self-service
    # `/Api/iam/keys` routes refuse service accounts: a leaked key must not
    # mint new keys, and a service account has no password-change flow to
    # bulk-revoke them.
    #
    # This module is not `Facet::App::ServiceAccounts`: that module provisions
    # the single service account a backend app owns.
    module ServiceAccounts
      # Maximum length of the operator-entered service-account id.
      SERVICE_ID_MAX_LENGTH = 40

      # The id is a lowercase DNS-label-like slug: letters, digits, and inner
      # hyphens, with no leading or trailing hyphen.
      SERVICE_ID_PATTERN = /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/

      # Reserved local-part prefix for app-owned service accounts. A standalone
      # service account cannot take it, so the two provisioning paths never
      # collide on the same address.
      RESERVED_SERVICE_ID_PREFIX = "app-"

      # The refusal for the key routes on a human account.
      HUMAN_ACCOUNT_MESSAGE = "API keys for human accounts are self-service — " \
                              "an account signs in and manages them on its API keys page"

      # The freshly created service account.
      record Created,
        id : String,
        email : String,
        name : String,
        roles : Array(String),
        default_role : String,
        organizational_unit : String

      # A freshly issued operator-managed key. `key` is the raw token — shown
      # exactly once.
      record IssuedKey,
        id : String,
        key : String,
        display_prefix : String,
        expires_at : String?,
        role_id : String

      # Creates a standalone service account for `auth_context` (an operator
      # browser session).
      #
      # The resulting content runs the account authority check under the real
      # caller context, so the caller cannot assign a role above its level.
      # The account itself is created under the system principal with the
      # caller account id as the actioner: the protected `service_account`
      # field bypasses `AccountFieldGuard`, and the mutation records the
      # operator as its actioner.
      def self.create(
        db : DB::Connection,
        id : String,
        name : String,
        roles : Array(String),
        auth_context : RBAC::AuthContext,
        *,
        organizational_unit : String? = nil,
      ) : Created | Facet::ServiceError
        id = id.strip
        name = name.strip
        if error = validate_id(id)
          return error
        end
        return Facet::ServiceError.new(422, "'name' must not be blank") if name.empty?
        return Facet::ServiceError.new(422, "'roles' must not be empty") if roles.empty?
        if error = role_reference_error(db, roles)
          return error
        end

        ou = organizational_unit.try(&.strip)
        ou = "/" if ou.nil? || ou.empty?

        email = email_for(id, IAM::Policy.service_account_email_domain(db))
        if email_taken?(db, email)
          return Facet::ServiceError.new(422,
            "The email '#{email}' is already used by another account — choose a different id")
        end

        default_role = roles.first
        content = account_content(email, name, roles, default_role, ou)

        if denial = RBAC::RoleAuthority.authorize_transition(
             db, "create", "iam", "Account", nil, JSON.parse(content), auth_context,
           )
          return denial
        end

        result = Document::Create.call(
          db, "iam", "Account", content,
          RBAC::AuthContext.system(auth_context.account_id),
          doc_id: Util::ScriptHelpers.ulid,
        )

        case result
        in Facet::ServiceError
          result
        in Document::Create::Result
          stored_ou = result.projection.content["organizational_unit"]?.try(&.as_s?) || ou
          Created.new(
            id: result.projection.id,
            email: email,
            name: name,
            roles: roles,
            default_role: default_role,
            organizational_unit: stored_ou,
          )
        end
      end

      # Validates the target account for the operator key routes. Checks, in
      # order: the account is live (404), it is a service account (422), its
      # role ceiling is at or below the caller level (403), and — when asked —
      # it is active and not the service account of a live app.
      def self.validate_key_target(
        db : DB::Connection,
        account_id : String,
        auth_context : RBAC::AuthContext,
        *,
        require_active : Bool = false,
        forbid_app_linked : Bool = false,
      ) : Helpers::AccountRow | Facet::ServiceError
        account = Helpers.find_account_by_id(db, account_id)
        return Facet::ServiceError.new(404, "Account not found") if account.nil?

        unless account[:service_account]
          return Facet::ServiceError.new(422, HUMAN_ACCOUNT_MESSAGE)
        end

        if denial = RBAC::RoleAuthority.target_account_ceiling_denial(db, account_id, auth_context)
          return denial
        end

        if require_active && account[:status] != "active"
          return Facet::ServiceError.new(422, "Account is #{account[:status]}")
        end

        if forbid_app_linked && app_linked_account?(db, account_id)
          return Facet::ServiceError.new(422,
            "This service account belongs to an app — use POST /Api/app/:id/api-key for the app's key")
        end

        account
      end

      # Validates the target then issues the key, in one call for the route.
      def self.issue_key_for_account(
        db : DB::Connection,
        account_id : String,
        name : String,
        role_ref : String?,
        expires_at : String?,
        auth_context : RBAC::AuthContext,
      ) : IssuedKey | Facet::ServiceError
        target = validate_key_target(db, account_id, auth_context,
          require_active: true, forbid_app_linked: true)
        return target if target.is_a?(Facet::ServiceError)

        issue_key(db, target, name, role_ref, expires_at, auth_context)
      end

      # Issues a key for a validated service account. Resolves the pinned
      # role (explicit, then `default_role`, then the account's only role),
      # runs the pinned-role authority check, and delegates to `ApiKey.issue`.
      def self.issue_key(
        db : DB::Connection,
        account : Helpers::AccountRow,
        name : String,
        role_ref : String?,
        expires_at : String?,
        auth_context : RBAC::AuthContext,
      ) : IssuedKey | Facet::ServiceError
        role = role_ref || default_key_role(account)
        unless role
          return Facet::ServiceError.new(422,
            "'role' is required — the account holds several roles and has no default role")
        end

        unless role.starts_with?("iam.Roles.")
          return Facet::ServiceError.new(422,
            "role must be a fully-qualified role reference (iam.Roles.{name})")
        end

        if denial = RBAC::RoleAuthority.authorize_pinned_role(db, role, auth_context)
          return denial
        end

        result = ApiKey.issue(
          db, account[:id], role, name, expires_at,
          source: "http",
          restrict_to_role: nil,
          allow_service_account: true,
          issued_by: auth_context.account_id,
        )
        return result if result.is_a?(Facet::ServiceError)

        IssuedKey.new(
          id: result.id,
          key: result.key,
          display_prefix: result.display_prefix,
          expires_at: result.expires_at,
          role_id: role,
        )
      end

      # The service-account email for an id and domain.
      def self.email_for(id : String, domain : String) : String
        "#{id}@#{domain}"
      end

      # Validates the operator-entered id. Returns the 422 refusal or nil.
      def self.validate_id(id : String) : Facet::ServiceError?
        return Facet::ServiceError.new(422, "'id' must not be blank") if id.empty?
        if id.size > SERVICE_ID_MAX_LENGTH
          return Facet::ServiceError.new(422,
            "'id' must be at most #{SERVICE_ID_MAX_LENGTH} characters")
        end
        if id.starts_with?(RESERVED_SERVICE_ID_PREFIX)
          return Facet::ServiceError.new(422,
            "'id' must not start with '#{RESERVED_SERVICE_ID_PREFIX}' — that prefix is reserved for app service accounts")
        end
        unless SERVICE_ID_PATTERN.matches?(id)
          return Facet::ServiceError.new(422,
            "'id' must be a lowercase slug: letters, digits, and inner hyphens only (for example 'test-service')")
        end
        nil
      end

      # ── Private ────────────────────────────────────────────────────────

      private def self.account_content(
        email : String,
        name : String,
        roles : Array(String),
        default_role : String,
        organizational_unit : String,
      ) : String
        {
          "email"               => email,
          "name"                => name,
          "status"              => "active",
          "roles"               => roles,
          "default_role"        => default_role,
          "service_account"     => true,
          "organizational_unit" => organizational_unit,
        }.to_json
      end

      # Validates every role reference before the authority check, so a
      # malformed or unknown role answers the same 422 the key service uses
      # instead of a bare authority denial.
      private def self.role_reference_error(
        db : DB::Connection,
        roles : Array(String),
      ) : Facet::ServiceError?
        roles.each do |role_ref|
          unless role_ref.starts_with?("iam.Roles.")
            return Facet::ServiceError.new(422,
              "role must be a fully-qualified role reference (iam.Roles.{name})")
          end
          if Helpers.find_role_content(db, role_ref).nil?
            return Facet::ServiceError.new(422, "Role '#{role_ref}' does not exist")
          end
        end
        nil
      end

      private def self.email_taken?(db : DB::Connection, email : String) : Bool
        !db.query_one?(
          "SELECT 1 FROM projections WHERE domain = 'iam' AND doc_type = 'Account' " \
          "AND deleted_at IS NULL AND LOWER(content->>'email') = LOWER($1)",
          email,
          as: Int32,
        ).nil?
      end

      # The default pinned role when the request names none: `default_role`
      # when set, else the single assigned role, else nil.
      private def self.default_key_role(account : Helpers::AccountRow) : String?
        if default_role = account[:default_role]
          return default_role unless default_role.empty?
        end
        return account[:roles].first if account[:roles].size == 1
        nil
      end

      # True when a live `app.App` points `service_account_id` at the
      # account (qualified or bare reference form).
      private def self.app_linked_account?(db : DB::Connection, account_id : String) : Bool
        qualified = "iam.Account.#{account_id}"
        !db.query_one?(
          <<-SQL,
            SELECT 1 FROM projections
            WHERE domain = 'app' AND doc_type = 'App' AND deleted_at IS NULL
              AND content->>'service_account_id' IN ($1, $2)
            LIMIT 1
          SQL
          qualified, account_id,
          as: Int32,
        ).nil?
      end
    end
  end
end
