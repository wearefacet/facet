# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../database"
require "../secrets/store"
require "./api_key"
require "./enroll_token"
require "./login_throttle"
require "./redis_session"

module Facet
  module IAM
    # Revokes every credential derived from an account's password.
    #
    # A password reset, password change, or operator temporary-password issue
    # must invalidate credentials minted under the old password: every Redis
    # session is deleted (so the next refresh fails) and every API key is
    # soft-revoked (so the next request fails). Live access tokens remain
    # valid only until their short TTL, and the per-request live-principal
    # check still applies.
    #
    # The password slot is the durable revocation record: its `version`
    # increments and its `set_at` advances inside the password transaction.
    # `revoke_api_keys` runs in the same transaction so the durable API-key
    # revocation commits with the password write. `delete_sessions` runs
    # after commit and logs a Redis failure instead of skipping the durable
    # revocation. A session that survives a Redis failure is still refused
    # on refresh: `password_changed?` compares the session's stored password
    # version (or, for a legacy session without one, its creation time)
    # against the live password slot.
    module CredentialRevocation
      Log = ::Log.for("facet.iam.credential_revocation")

      # Soft-revokes every live API key for `account_id`. Call inside the
      # password transaction.
      def self.revoke_api_keys(db : DB::Connection, account_id : String) : Nil
        ApiKey.revoke_all_for_account(db, account_id)
      end

      # Deletes every Redis session and pending login token for `account_id`.
      # Call after the password transaction commits. A Redis failure is
      # logged and does not undo or hide the durable API-key revocation;
      # pending tokens also carry the password version, so verification
      # rejects them once Redis is reachable.
      def self.delete_sessions(account_id : String) : Nil
        RedisSession.delete_account_sessions(account_id)
        LoginThrottle.clear_account_challenges(account_id)
        EnrollToken.delete_account_tokens(account_id)
      rescue ex
        Log.warn(exception: ex) { "Could not delete Redis sessions for account #{account_id}" }
      end

      # Returns the current password-slot version for `account_id`, or `nil`
      # when the account holds no password credential. Callers stamp it on
      # newly minted sessions.
      def self.password_version(db : DB::Connection, account_id : String) : Int32?
        Secrets.version(db, "iam.Account.#{account_id}", "password")
      end

      # Returns true when `session` was minted under an older password write.
      # A session stores the password version it was minted under; a legacy
      # session without one falls back to comparing its creation time against
      # the password slot's `set_at`. Both checks read the durable password
      # row, so a session that escaped Redis deletion still cannot refresh.
      # `created_at` has whole-second precision while `set_at` carries
      # microseconds, so the fallback compares whole seconds: a write in the
      # same second as the session creation is not distinguishable.
      def self.password_changed?(db : DB::Connection, session : RedisSession::Session) : Bool
        ref = "iam.Account.#{session.account_id}"
        current = Secrets.version(db, ref, "password")
        if stored = session.password_version
          return stored != current
        end

        changed_at = Secrets.last_set_at(db, ref, "password")
        return false if changed_at.nil?
        created_at = parse_session_time(session.created_at)
        return true if created_at.nil?
        changed_at.to_unix > created_at.to_unix
      end

      private def self.parse_session_time(raw : String) : Time?
        return nil if raw.empty?
        Time.parse_rfc3339(raw)
      rescue
        nil
      end
    end
  end
end
