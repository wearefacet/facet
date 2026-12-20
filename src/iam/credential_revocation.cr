# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../database"
require "./api_key"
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
    # The two parts run at different times. `revoke_api_keys` runs inside the
    # password transaction so the durable revocation commits with the password
    # write. `delete_sessions` runs after commit and logs a Redis failure
    # instead of skipping the durable revocation.
    module CredentialRevocation
      Log = ::Log.for("facet.iam.credential_revocation")

      # Soft-revokes every live API key for `account_id`. Call inside the
      # password transaction.
      def self.revoke_api_keys(db : DB::Connection, account_id : String) : Nil
        ApiKey.revoke_all_for_account(db, account_id)
      end

      # Deletes every Redis session for `account_id`. Call after the password
      # transaction commits. A Redis failure is logged and does not undo or
      # hide the durable API-key revocation.
      def self.delete_sessions(account_id : String) : Nil
        RedisSession.delete_account_sessions(account_id)
      rescue ex
        Log.warn(exception: ex) { "Could not delete Redis sessions for account #{account_id}" }
      end
    end
  end
end
