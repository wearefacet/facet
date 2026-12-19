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
    module CredentialRevocation
      # Deletes every session and revokes every live API key for `account_id`.
      def self.revoke_all(db : DB::Connection, account_id : String) : Nil
        RedisSession.delete_account_sessions(account_id)
        ApiKey.revoke_all_for_account(db, account_id)
      end
    end
  end
end
