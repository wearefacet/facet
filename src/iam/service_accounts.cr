# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "random/secure"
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
      # Placeholder email domain for service accounts. `.invalid` is a
      # reserved TLD: the address can never receive mail.
      SERVICE_EMAIL_DOMAIN = "service.facet.invalid"

      # The slug fallback when the account name carries no ASCII letter or
      # digit.
      DEFAULT_SLUG = "service-account"

      # Maximum length of the name-derived slug part of the email.
      SLUG_MAX_LENGTH = 40

      # Length of the collision suffix appended to the slug.
      SUFFIX_LENGTH = 4

      # Number of suffixed email attempts after the base email is taken.
      EMAIL_COLLISION_ATTEMPTS = 10

      # Characters used by the collision suffix (lowercase ASCII alphanumeric).
      SUFFIX_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789"

      # The refusal for the key routes on a human account.
      HUMAN_ACCOUNT_MESSAGE = "API keys for human accounts are self-service — " \
                              "an account signs in and manages them on its API keys page"

      # The freshly created service account.
      record Created,
        id : String,
        email : String,
        name : String,
        roles : Array(String),
        default_role : String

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
        name : String,
        roles : Array(String),
        auth_context : RBAC::AuthContext,
      ) : Created | Facet::ServiceError
        return Facet::ServiceError.new(422, "'name' must not be blank") if name.strip.empty?
        return Facet::ServiceError.new(422, "'roles' must not be empty") if roles.empty?
        if error = role_reference_error(db, roles)
          return error
        end

        email = allocate_email(db, name)
        return email if email.is_a?(Facet::ServiceError)

        default_role = roles.first
        content = account_content(email, name, roles, default_role)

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
          Created.new(
            id: result.projection.id,
            email: email,
            name: name,
            roles: roles,
            default_role: default_role,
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

      # The service-account email slug for a display name: ASCII lowercase,
      # non-alphanumeric runs collapsed to one `-`, trimmed of leading and
      # trailing `-`, capped to `SLUG_MAX_LENGTH`.
      def self.slug_for(name : String) : String
        slug = name.downcase.gsub(/[^a-z0-9]+/, "-")
        slug = slug.gsub(/\A-+|-+\z/, "")
        if slug.size > SLUG_MAX_LENGTH
          slug = slug[0, SLUG_MAX_LENGTH].gsub(/-+\z/, "")
        end
        slug.empty? ? DEFAULT_SLUG : slug
      end

      # The service-account email for a slug.
      def self.email_for(slug : String) : String
        "svc.#{slug}@#{SERVICE_EMAIL_DOMAIN}"
      end

      # ── Private ────────────────────────────────────────────────────────

      private def self.account_content(
        email : String,
        name : String,
        roles : Array(String),
        default_role : String,
      ) : String
        {
          "email"               => email,
          "name"                => name,
          "status"              => "active",
          "roles"               => roles,
          "default_role"        => default_role,
          "service_account"     => true,
          "organizational_unit" => "/",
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

      # Allocates a live-free service-account email for `name`. On a
      # collision, appends a random suffix to the slug and retries a bounded
      # number of times.
      private def self.allocate_email(
        db : DB::Connection,
        name : String,
      ) : String | Facet::ServiceError
        slug = slug_for(name)
        candidate = email_for(slug)
        return candidate unless email_taken?(db, candidate)

        EMAIL_COLLISION_ATTEMPTS.times do
          candidate = email_for("#{slug}-#{random_suffix}")
          return candidate unless email_taken?(db, candidate)
        end

        Facet::ServiceError.new(422,
          "Could not allocate a unique service-account email — try a different name")
      end

      private def self.email_taken?(db : DB::Connection, email : String) : Bool
        !db.query_one?(
          "SELECT 1 FROM projections WHERE domain = 'iam' AND doc_type = 'Account' " \
          "AND deleted_at IS NULL AND LOWER(content->>'email') = LOWER($1)",
          email,
          as: Int32,
        ).nil?
      end

      private def self.random_suffix : String
        bytes = Random::Secure.random_bytes(SUFFIX_LENGTH)
        String.build(SUFFIX_LENGTH) do |io|
          bytes.each do |byte|
            io << SUFFIX_ALPHABET[byte % SUFFIX_ALPHABET.size]
          end
        end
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
