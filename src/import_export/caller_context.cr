# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../rbac"
require "../iam/helpers"
require "../iam/live_principal"

module Facet
  module ImportExport
    # Rebuilds an enqueue-time caller identity into an execution-time
    # `RBAC::AuthContext`, shared by the export and import job handlers.
    #
    # The account, role assignment, role, app, grant, and API key re-read
    # from their live state when the job runs, so a revocation or
    # authorization change between enqueue and execution applies. A revoked
    # or unusable identity raises `Jobs::JobError`: silently downgrading the
    # caller would hide the authorization change.
    module CallerContext
      Log = ::Log.for("facet.import_export.caller_context")

      # The only account id allowed to rebuild into the system bypass
      # without a role assignment. The default system principal carries
      # this id; every real account carries a qualified account id.
      SYSTEM_ACCOUNT_ID = "system"

      # The plain identity fields both job payloads carry.
      record Caller,
        account_id : String,
        role_id : String?,
        app_id : String?,
        api_key_id : String?

      # The identity fields every job payload that rebuilds a caller carries.
      # A payload class includes this module so `rebuild_context` needs no
      # per-handler copy.
      module PayloadFields
        abstract def account_id : String
        abstract def role_id : String?
        abstract def app_id : String?
        abstract def api_key_id : String?

        def rebuild_context(db : DB::Connection) : RBAC::AuthContext
          ImportExport::CallerContext.rebuild(db, account_id, role_id, app_id, api_key_id)
        end
      end

      # Rebuilds the stored identity into a live authorization context. An
      # identity without a role, app, or API key is refused unless its
      # account id is the system account. The check fails closed: a stored
      # payload cannot turn an arbitrary account into the system bypass.
      def self.rebuild(db : DB::Connection, caller : Caller) : RBAC::AuthContext
        if caller.app_id.nil? && caller.api_key_id.nil? && caller.role_id.nil?
          unless caller.account_id == SYSTEM_ACCOUNT_ID
            raise Jobs::JobError.new("Import/export job carries no role id for account #{caller.account_id}")
          end
          return RBAC::AuthContext.system(caller.account_id)
        end

        role_id = caller.role_id ||
                  raise Jobs::JobError.new("Import/export job carries no role id for account #{caller.account_id}")

        IAM::LivePrincipal.auth_context!(db, caller.account_id, role_id, caller.app_id, caller.api_key_id)
      rescue ex : IAM::LivePrincipal::Invalid
        raise Jobs::JobError.new("Import/export #{ex.message}")
      end

      # Rebuilds the caller carried by a job payload.
      def self.rebuild(
        db : DB::Connection,
        account_id : String,
        role_id : String?,
        app_id : String?,
        api_key_id : String?,
      ) : RBAC::AuthContext
        rebuild(db, Caller.new(account_id: account_id, role_id: role_id, app_id: app_id, api_key_id: api_key_id))
      end

      # The role reference a job payload carries for a real caller: the
      # qualified `iam.Roles` projection id — the exact form
      # `IAM::Helpers.find_role_content` resolves at execution time.
      # `ActiveRole#role_id` is the role's own `name` field (e.g. `admin`),
      # not the reference; the payload builders must stamp through here.
      def self.role_reference(auth : RBAC::AuthContext) : String?
        principal = auth.principal
        return nil unless principal.is_a?(RBAC::Principal::Real)
        "iam.Roles.#{principal.active_role.role_id}"
      end

      # Extracts the identity references a job payload carries. Returns `nil`
      # when the payload has no account id or is not a JSON object.
      def self.caller_from_payload(payload : Hash(String, JSON::Any)) : Caller?
        account_id = payload["account_id"]?.try(&.as_s?)
        return nil unless account_id

        Caller.new(
          account_id: account_id,
          role_id: payload["role_id"]?.try(&.as_s?),
          app_id: payload["app_id"]?.try(&.as_s?),
          api_key_id: payload["api_key_id"]?.try(&.as_s?),
        )
      end

      def self.caller_from_payload(payload : JSON::Any) : Caller?
        hash = payload.as_h?
        hash ? caller_from_payload(hash) : nil
      end

      # Full caller provenance match: the job's stored account, role, app,
      # and API key must all equal the live request's identity. A different
      # app, key, or role for the same account is not the requester.
      def self.same_provenance?(caller : Caller, auth : RBAC::AuthContext) : Bool
        caller.account_id == auth.account_id &&
          caller.role_id == role_reference(auth) &&
          caller.app_id == auth.app_id &&
          caller.api_key_id == auth.api_key_id
      end

      # Nilable wrapper around `rebuild` for HTTP routes whose refusal is a
      # non-disclosing `404`: a stored caller that is no longer live answers
      # `nil`.
      def self.rebuild_or_nil(db : DB::Connection, caller : Caller) : RBAC::AuthContext?
        rebuild(db, caller)
      rescue Jobs::JobError
        nil
      end
    end
  end
end
