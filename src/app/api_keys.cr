# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../error"
require "../iam/account_patch"
require "../iam/api_key"
require "../iam/helpers"
require "../rbac"
require "./service_accounts"
require "../util/time_helper"

module Facet
  module App
    # App-owned API keys: issue (with rotate), active-key lookup, and revoke,
    # all scoped by the `app_id` column on `api_keys`.
    #
    # An app API key is a row in the existing `api_keys` table issued against
    # the app's service account (`App::ServiceAccounts.ensure`). The row pins
    # `{account: service account, role: service_role_id}` and carries
    # `app_id`. Verification and the request path treat the key exactly like
    # an OAuth app token: effective reach = grant ∩ pinned role, the same
    # `app_scoped` contract.
    #
    # Route-level policy: **one active key per app**. Issuing when an active
    # key exists is a rotation — the old row is revoked and the new one
    # issued in the same transaction. Keys never enter the event log; the
    # one-time raw token is the only disclosure.
    module ApiKeys
      # The freshly issued key. `key` is the raw token — shown exactly once.
      record Issued,
        id : String,
        key : String,
        display_prefix : String,
        service_account_id : String,
        role_id : String

      # The active key row of an app — never contains secret material.
      record Active,
        id : String,
        display_prefix : String,
        role_id : String,
        created_at : Time,
        last_used_at : Time?

      # Issues a key for the app, rotating any active key. Atomic: the
      # service-account provisioning (idempotent), the role sync, the old
      # key's revocation, and the new row share one transaction.
      #
      # Rejected when the app is missing (404), is not a backend app
      # (422), carries no `service_role_id` (422), the service role's
      # connectivity excludes the `api` channel (422), the app's grants
      # do not intersect the role's permission lines (422), or the role
      # misses a required grant action (422) — the role is part
      # of the app document, set from the wizard's permissions step or the
      # app's Settings tab.
      #
      # `caller` is the operator issuing the key. The service identity is
      # re-checked against the caller's authority
      # (`RBAC::RoleAuthority.authorize_app_service_identity`): a caller may
      # not issue a key for a service identity above its own reach, even one
      # an admin pinned earlier. System and preview callers bypass.
      def self.issue(db : DB::Connection, app_id : String, caller : RBAC::AuthContext) : Issued | Facet::ServiceError
        prelude = load_issue_prelude(db, app_id)
        return prelude if prelude.is_a?(Facet::ServiceError)
        content, role_id, role_content = prelude

        if denial = RBAC::RoleAuthority.authorize_app_service_identity(db, role_id, content["grants"]?, caller)
          return denial
        end

        if denial = grant_intersection_gate(content, role_id, role_content)
          return denial
        end

        slug = content["slug"]?.try(&.as_s?) || ""
        display_name = content["name"]?.try(&.as_s?) || slug

        issued = nil
        error = nil

        Database.with_transaction(db, ignore_if_set: true) do |txn|
          ensured = ServiceAccounts.ensure(txn, app_id, slug, display_name, role_id)
          if ensured.is_a?(Facet::ServiceError)
            error = ensured
            next
          end
          account_id = ensured

          # Keep the "exactly one role" invariant: a rotate that picked a
          # different service role re-pins the account in the same
          # transaction.
          account = IAM::Helpers.find_account_by_id(txn, account_id)
          if account && (account[:roles] != [role_id])
            patch = {
              "roles"        => [role_id],
              "default_role" => role_id,
            }.to_json
            result = IAM::AccountPatch.call(txn, account_id, patch)
            if result.is_a?(Facet::ServiceError)
              error = Facet::ServiceError.new(500, "Service account role sync failed")
              next
            end
          end

          # Rotation: one active key per app, revoked and replaced here.
          revoke_active(txn, app_id)

          created = IAM::ApiKey.generate(
            txn,
            account_id,
            role_id,
            key_name(slug),
            nil,
            app_id,
          )

          IAM::Helpers.write_login_event(
            txn,
            account_id,
            "api_key_created",
            "App=#{slug} Role=#{role_id} Prefix=#{created.display_prefix}",
            app: app_id,
          )

          issued = Issued.new(
            id: created.id,
            key: created.key,
            display_prefix: created.display_prefix,
            service_account_id: account_id,
            role_id: role_id,
          )
        end

        return error.as(Facet::ServiceError) if error
        issued.as(Issued)
      end

      # Loads the app's active key row, if any. Never exposes the secret.
      def self.active_key(db : DB::Connection, app_id : String) : Active?
        db.query_one?(
          <<-SQL,
            SELECT id, display_prefix, role_id, created_at, last_used_at
            FROM api_keys
            WHERE app_id = $1 AND revoked_at IS NULL
            ORDER BY created_at DESC
            LIMIT 1
          SQL
          app_id
        ) do |rs|
          Active.new(
            id: rs.read(String),
            display_prefix: rs.read(String),
            role_id: rs.read(String),
            created_at: rs.read(Time),
            last_used_at: rs.read(Time?),
          )
        end
      end

      # Soft-revokes every active key row of the app. Idempotent: a second
      # call returns `false`. Returns `true` when this call revoked a row.
      def self.revoke(db : DB::Connection, app_id : String) : Bool
        Database.with_transaction(db, ignore_if_set: true) do |txn|
          revoke_active(txn, app_id)
        end
      end

      # ── Private ────────────────────────────────────────────────────────

      # Loads and validates the app + its service role ahead of issuance:
      # the app exists, is a backend app, and its `service_role_id` names a
      # live role whose connectivity carries the `api` channel. Returns the
      # prelude ({content, role_id, role_content}) or the ServiceError to
      # answer with.
      private def self.load_issue_prelude(db : DB::Connection, app_id : String) : {Hash(String, JSON::Any), String, JSON::Any} | Facet::ServiceError
        app = load_app(db, app_id)
        return Facet::ServiceError.new(404, "App not found — use the app's projection id, not its slug") unless app

        content = app[:content].as_h
        return Facet::ServiceError.new(422, "App is not a backend app") unless content["client_type"]?.try(&.as_s?) == "confidential"

        role_id = content["service_role_id"]?.try(&.as_s?)
        return Facet::ServiceError.new(422, "Service role is not set") unless role_id
        role_content = IAM::Helpers.find_role_content(db, role_id)
        return Facet::ServiceError.new(422, "Service role is not set") unless role_content
        if denial = role_api_gate(role_content)
          return denial
        end

        {content, role_id, role_content}
      end

      # The connectivity gate for issuance: nil when the role's list
      # carries `api`, else the 422. A missing or malformed list reads as
      # empty — fail closed.
      private def self.role_api_gate(role_content : JSON::Any) : Facet::ServiceError?
        channels = role_content["connectivity"]?.try(&.as_a?) || return role_api_denial
        return nil if channels.any?(&.as_s?.try(&.==("api")))

        role_api_denial
      end

      private def self.role_api_denial : Facet::ServiceError
        Facet::ServiceError.new(422,
          "The service role's connectivity excludes the 'api' channel — enable it on the role first")
      end

      # The issuance-time grant ∩ role gate. Two refusals, both naming the
      # remedy, so the operator learns the problem at issuance instead of at
      # the first bare 401 (the request path fails closed):
      #
      # - an EMPTY grant ∩ role intersection — the key verifies but resolves
      #   no effective scope, so every request answers 401;
      # - a role that misses a required grant action — the intersection may
      #   be non-empty (the role covers other declared actions), but
      #   `GrantResolver.role_usable?` fails at every request (`write`
      #   expands to `create` + `update`; a role line `create` alone does
      #   not satisfy the pair).
      #
      # Runs only when both sides exist — an app with no grants, or a role
      # with no permission lines, has no intersection to check.
      private def self.grant_intersection_gate(
        content : Hash(String, JSON::Any),
        role_id : String,
        role_content : JSON::Any,
      ) : Facet::ServiceError?
        app_scope = RBAC::AppScope.from_content("", JSON::Any.new(content))
        return nil if app_scope.grants.empty?

        active_role = RBAC::ActiveRole.from_projection_content(role_content)
        return nil if active_role.permissions.empty?

        if RBAC::GrantResolver.resolve(app_scope, active_role).empty?
          return Facet::ServiceError.new(422, grant_intersection_message(app_scope, role_id))
        end

        required_actions_gate(app_scope, role_id, active_role)
      rescue ArgumentError
        nil
      end

      # The required-action half of the issuance gate: nil when the role
      # covers every required grant action (after the `write` expansion),
      # else the 422 naming the missing actions — the same gap the runtime
      # WARN reports (`GrantResolver.missing_required_actions`). The runtime
      # path stays as the backstop for keys issued before this gate existed
      # and for drift after issuance (grants widened, role narrowed).
      private def self.required_actions_gate(
        app_scope : RBAC::AppScope,
        role_id : String,
        active_role : RBAC::ActiveRole,
      ) : Facet::ServiceError?
        missing = RBAC::GrantResolver.missing_required_actions(app_scope, active_role)
        return nil if missing.empty?

        Facet::ServiceError.new(422,
          "The service role #{role_id} does not cover the app's required grant actions " \
          "(missing: #{missing.join(", ")}) — the key would be refused at every request. " \
          "Add the missing actions to the role's permission lines, or drop them from the grant."
        )
      end

      # Names the problem and the remedy: a role permission line whose reach
      # covers the grant target. The intersection is reach-overlap
      # (`Grant#intersects_reach?`), so a domain-wide line (`crm`), an
      # ancestor line, or the concrete target repeated on the role all
      # qualify. The gate fires only when the role's lines sit in other
      # domains, or every line that reaches a grant target carves it out
      # (`except`).
      private def self.grant_intersection_message(app_scope : RBAC::AppScope, role_id : String) : String
        remedies = app_scope.grants.map do |grant|
          domain_wide = %({"on": "#{grant.domain}", "action": "*"})
          concrete = %({"on": "#{grant.target}", "action": "*"})
          "#{domain_wide} or #{concrete}"
        end
        remedies.uniq!
        "The app's grants do not intersect the service role #{role_id}'s permissions — " \
        "the key would be refused at every request. Add a role permission line whose reach " \
        "covers each grant target (for each grant: #{remedies.join("; ")}) or widen the role."
      end

      private def self.load_app(db : DB::Connection, app_id : String) : NamedTuple(id: String, content: JSON::Any)?
        db.query_one?(
          "SELECT id, content FROM projections WHERE id = $1 AND domain = 'app' AND doc_type = 'App' AND deleted_at IS NULL",
          app_id
        ) do |rs|
          {id: rs.read(String), content: rs.read(JSON::Any)}
        end
      end

      private def self.revoke_active(db : DB::Connection, app_id : String) : Bool
        result = db.exec(
          "UPDATE api_keys SET revoked_at = now() WHERE app_id = $1 AND revoked_at IS NULL",
          app_id
        )
        result.rows_affected > 0
      end

      private def self.key_name(slug : String) : String
        "app:#{slug}"
      end
    end
  end
end
