# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "random/secure"
require "./redis_session"
require "./redis_script"

module Facet
  module IAM
    # One-shot password-change tokens in Redis. Login issues a token when the
    # account must change its password; the change-password route consumes the
    # token. Each consume decrements `attempts_remaining` in one guarded Lua
    # script; the store deletes the token when no attempts remain. The TTL caps
    # the token lifetime, and consumption never recreates an expired key.
    #
    # After a successful change the route burns the token and leaves a short
    # "used" marker. A retry that finds no token but the marker answers with
    # a distinct message: the change succeeded, so the caller signs in with
    # the new password.
    #
    # Key structure: `pwd_change:{token}` — hash `{account_id,
    # attempts_remaining}`. The used marker: `pwd_change:used:{token}`.
    module PwdChangeToken
      # Key prefix for one-shot password-change tokens (issued by login when
      # `must_change_pw` is true, consumed by the change-password route).
      PWD_CHANGE_PREFIX   = "pwd_change:"
      PWD_CHANGE_ATTEMPTS = 5

      # Key prefix of the "used" marker left after a successful change. It
      # sits under `PWD_CHANGE_PREFIX`, so the shared `pwd_change:` cleanup
      # sweep removes it too.
      USED_MARKER_PREFIX = "pwd_change:used:"

      # TTL of the "used" marker (seconds). The marker only needs to outlive
      # the retry the client sends after a lost response. A short window
      # keeps Redis clean.
      USED_MARKER_TTL_S = 300

      # Consumes one attempt without a read/write expiry race. A missing key
      # stays missing, and a live key keeps its current TTL.
      CONSUME_LUA = <<-LUA
        local account_id = redis.call("HGET", KEYS[1], "account_id")
        if not account_id or account_id == "" then
          return nil
        end
        local remaining = tonumber(redis.call("HGET", KEYS[1], "attempts_remaining"))
        if remaining == nil then
          return nil
        end
        if remaining <= 1 then
          redis.call("DEL", KEYS[1])
          return nil
        end
        redis.call("HSET", KEYS[1], "attempts_remaining", tostring(remaining - 1))
        return account_id
      LUA

      # Creates a one-shot password-change token for the given account.
      # Returns the opaque token. The caller gives it to the client.
      def self.create_pwd_change_token(account_id : String, ttl : Int32) : String
        token = Random::Secure.hex(32)
        Facet::Redis.with_client do |redis|
          Facet::Redis::Script.write_hash_with_ttl(redis,
            "#{PWD_CHANGE_PREFIX}#{token}", ttl, [
            "account_id", account_id,
            "attempts_remaining", PWD_CHANGE_ATTEMPTS.to_s,
          ])
        end
        token
      end

      # Atomically loads and validates a password-change token. Decrements
      # `attempts_remaining`; deletes the token when attempts are exhausted.
      # Returns the account_id if the token is valid and still has attempts
      # remaining, nil otherwise. A missing key is not recreated.
      def self.consume_pwd_change_token(token : String) : String?
        Facet::Redis.with_client do |redis|
          result = redis.eval(CONSUME_LUA,
            keys: ["#{PWD_CHANGE_PREFIX}#{token}"], args: [] of String)
          result.is_a?(String) ? result : nil
        end
      end

      # Deletes a password-change token (called after a successful password
      # change so the token cannot be replayed).
      def self.delete_pwd_change_token(token : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.del("#{PWD_CHANGE_PREFIX}#{token}")
        end
      end

      # Leaves a short-TTL "used" marker after a successful password change.
      # A retry that finds no token but the marker knows the change succeeded.
      def self.mark_pwd_change_token_used(token : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.set("#{USED_MARKER_PREFIX}#{token}", "1", ex: USED_MARKER_TTL_S)
        end
      end

      # Returns true when the token was consumed by a successful password
      # change and the marker has not expired yet.
      def self.used_pwd_change_token?(token : String) : Bool
        Facet::Redis.with_client do |redis|
          result = redis.exists("#{USED_MARKER_PREFIX}#{token}")
          result.is_a?(Int64) && result > 0
        end
      end
    end
  end
end
