# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./redis_session"
require "./redis_script"

module Facet
  module IAM
    # Login throttle state in Redis: the account lockout flag and the
    # brute-force attempt counters for password login and MFA verify.
    #
    # ## Key structure
    #
    # - `login_lockout:{account_id}` — present while the account is locked out.
    # - `pwd_attempts:{account_id}` — failed password attempts for an account.
    # - `pwd_attempts:ip:{ip}` — failed password attempts from one client
    #   IP address. `{ip}` is the resolved client IP (`Util::ClientIp` —
    #   a bare host, never a port).
    # - `mfa_verify_attempts:{account_id}` — failed MFA verify attempts.
    # - `mfa_confirm_attempts:{account_id}` — reserved recent-confirmation
    #   attempts (password or active MFA code) on MFA management routes.
    # - `change_password_attempts:{account_id}` — failed `old_password`
    #   attempts at `/Api/iam/change-password`.
    # - `challenge_issue_attempts:{account_id}` — MFA challenges opened by
    #   repeated logins in the window.
    # - `challenge_active:{account_id}` — the account's current live challenge
    #   id. A new login replaces (and deletes) the previous challenge.
    # - `pwd_reset:account:{account_id}` — password-reset request cooldown
    #   for one account.
    # - `pwd_reset:ip:{ip}` — password-reset request cooldown for one client
    #   IP.
    #
    # Each counter sets its TTL on the first increment and repairs a missing
    # TTL on every later hit. A valid TTL is not extended. `reset_pwd_attempts` deletes the password counters after a
    # successful login. The password-reset cooldowns are atomic `SET … NX
    # EX` claims instead of counters: the first request in the window wins
    # the key, and every later request loses until the key expires.
    module LoginThrottle
      # Checks whether the account is locked out.
      def self.locked_out?(account_id : String) : Bool
        Facet::Redis.with_client do |redis|
          result = redis.exists("login_lockout:#{account_id}")
          result.is_a?(Int64) && result > 0
        end
      end

      # Sets a login lockout for the account.
      def self.set_lockout(account_id : String, ttl : Int32 = 300) : Nil
        Facet::Redis.with_client do |redis|
          redis.set("login_lockout:#{account_id}", "1", ex: ttl)
        end
      end

      # Increments a brute-force attempt counter and repairs a missing TTL.
      # A valid existing TTL is not extended. Returns the new count.
      private def self.bump_attempt(key : String, ttl : Int32 = 300) : Int32
        Facet::Redis.with_client do |redis|
          Facet::Redis::Script.increment_with_ttl_repair(redis, key, ttl)
        end
      end

      # Reads a brute-force attempt counter without incrementing it.
      private def self.attempt_count(key : String) : Int32
        Facet::Redis.with_client do |redis|
          val = redis.get(key)
          val.is_a?(String) ? val.to_i : 0
        end
      end

      # Increments and returns the password attempt counter for an account.
      # Returns the new count.
      def self.increment_pwd_attempts(account_id : String) : Int32
        bump_attempt("pwd_attempts:#{account_id}")
      end

      # Returns the current password attempt count for an account (without
      # incrementing).
      def self.get_pwd_attempts(account_id : String) : Int32
        attempt_count("pwd_attempts:#{account_id}")
      end

      # Increments the per-IP password attempt counter.
      def self.increment_ip_attempts(ip : String) : Int32
        bump_attempt("pwd_attempts:ip:#{ip}")
      end

      # Returns the current per-IP attempt count.
      def self.get_ip_attempts(ip : String) : Int32
        attempt_count("pwd_attempts:ip:#{ip}")
      end

      # Resets password attempt counters for an account and IP.
      def self.reset_pwd_attempts(account_id : String, ip : String? = nil) : Nil
        Facet::Redis.with_client do |redis|
          redis.del("pwd_attempts:#{account_id}")
          if ip
            redis.del("pwd_attempts:ip:#{ip}")
          end
        end
      end

      # Redis key prefix for the MFA verify brute-force limiter.
      MFA_VERIFY_PREFIX = "mfa_verify_attempts:"
      # TTL (seconds) for the attempt counter window.
      MFA_VERIFY_TTL = 300

      # Increments and returns the MFA verify attempt count for an account.
      # Repairs a missing 5-minute TTL without extending a valid TTL.
      def self.increment_mfa_verify_attempts(account_id : String) : Int32
        bump_attempt("#{MFA_VERIFY_PREFIX}#{account_id}", MFA_VERIFY_TTL)
      end

      # Returns the current MFA verify attempt count (without incrementing).
      def self.get_mfa_verify_attempts(account_id : String) : Int32
        attempt_count("#{MFA_VERIFY_PREFIX}#{account_id}")
      end

      # Resets the MFA verify attempt counter (called on success).
      def self.reset_mfa_verify_attempts(account_id : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.del("#{MFA_VERIFY_PREFIX}#{account_id}")
        end
      end

      # Redis key prefix for the MFA management recent-confirmation limiter.
      MFA_CONFIRM_PREFIX = "mfa_confirm_attempts:"
      # TTL (seconds) for the recent-confirmation attempt counter window.
      MFA_CONFIRM_TTL = 300

      # Increments and returns the recent-confirmation attempt count for an
      # account. Repairs a missing 5-minute TTL without extending a valid TTL.
      def self.increment_mfa_confirm_attempts(account_id : String) : Int32
        bump_attempt("#{MFA_CONFIRM_PREFIX}#{account_id}", MFA_CONFIRM_TTL)
      end

      # Atomically reserves one recent-confirmation attempt. Returns the new
      # count when the attempt is within `limit`, or nil when the counter has
      # already reached `limit`. Does not increment past the limit. Parallel
      # requests cannot all pass the limit check before any increment runs.
      def self.reserve_mfa_confirm_attempt(
        account_id : String,
        limit : Int32,
        ttl : Int32 = MFA_CONFIRM_TTL,
      ) : Int32?
        key = "#{MFA_CONFIRM_PREFIX}#{account_id}"
        Facet::Redis.with_client do |redis|
          result = redis.eval(
            <<-LUA,
            local ttl = tonumber(ARGV[2])
            if ttl == nil then
              return redis.error_reply("invalid TTL")
            end
            if redis.call("EXISTS", KEYS[1]) == 1 and redis.call("TTL", KEYS[1]) == -1 then
              redis.call("EXPIRE", KEYS[1], ttl)
            end
            local current = tonumber(redis.call("GET", KEYS[1]) or "0")
            local limit = tonumber(ARGV[1])
            if current >= limit then
              return -1
            end
            local count = redis.call("INCR", KEYS[1])
            if redis.call("TTL", KEYS[1]) == -1 then
              redis.call("EXPIRE", KEYS[1], ttl)
            end
            return count
          LUA
            keys: [key],
            args: [limit.to_s, ttl.to_s],
          )
          count = result.is_a?(Int64) ? result.to_i : -1
          count < 0 ? nil : count
        end
      end

      # Returns the current recent-confirmation attempt count (without
      # incrementing).
      def self.get_mfa_confirm_attempts(account_id : String) : Int32
        attempt_count("#{MFA_CONFIRM_PREFIX}#{account_id}")
      end

      # Resets the recent-confirmation attempt counter (called on success).
      def self.reset_mfa_confirm_attempts(account_id : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.del("#{MFA_CONFIRM_PREFIX}#{account_id}")
        end
      end

      # Redis key prefix for the change-password `old_password` limiter.
      CHANGE_PASSWORD_PREFIX = "change_password_attempts:"
      # TTL (seconds) for the change-password attempt counter window.
      CHANGE_PASSWORD_TTL = 300

      # Increments and returns the change-password attempt count for an
      # account. Repairs a missing 5-minute TTL without extending a valid TTL.
      def self.increment_change_password_attempts(account_id : String) : Int32
        bump_attempt("#{CHANGE_PASSWORD_PREFIX}#{account_id}", CHANGE_PASSWORD_TTL)
      end

      # Returns the current change-password attempt count (without
      # incrementing).
      def self.get_change_password_attempts(account_id : String) : Int32
        attempt_count("#{CHANGE_PASSWORD_PREFIX}#{account_id}")
      end

      # Resets the change-password attempt counter (called on success).
      def self.reset_change_password_attempts(account_id : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.del("#{CHANGE_PASSWORD_PREFIX}#{account_id}")
        end
      end

      # Redis key prefix for the MFA-challenge creation limiter.
      CHALLENGE_ISSUE_PREFIX = "challenge_issue_attempts:"
      # TTL (seconds) for the challenge-creation counter window. Matches the
      # challenge TTL so the window spans a challenge's whole life.
      CHALLENGE_ISSUE_TTL = 300

      # Increments and returns the MFA-challenge creation count for an
      # account. Repairs a missing 5-minute TTL without extending a valid TTL.
      def self.increment_challenge_issues(account_id : String) : Int32
        bump_attempt("#{CHALLENGE_ISSUE_PREFIX}#{account_id}", CHALLENGE_ISSUE_TTL)
      end

      # Returns the current MFA-challenge creation count (without
      # incrementing).
      def self.get_challenge_issues(account_id : String) : Int32
        attempt_count("#{CHALLENGE_ISSUE_PREFIX}#{account_id}")
      end

      # Resets the MFA-challenge creation counter (called after a passed
      # challenge).
      def self.reset_challenge_issues(account_id : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.del("#{CHALLENGE_ISSUE_PREFIX}#{account_id}")
        end
      end

      # Redis key that names an account's current live MFA challenge, so a new
      # login replaces the previous one instead of opening a parallel one.
      CHALLENGE_ACTIVE_PREFIX = "challenge_active:"

      # Names `challenge_id` as the account's live challenge, deleting the
      # previous one it replaced. Returns the replaced challenge id, or nil
      # when there was none.
      def self.track_active_challenge(account_id : String, challenge_id : String, ttl : Int32 = CHALLENGE_ISSUE_TTL) : String?
        Facet::Redis.with_client do |redis|
          key = "#{CHALLENGE_ACTIVE_PREFIX}#{account_id}"
          previous = redis.get(key)
          redis.set(key, challenge_id, ex: ttl)
          if previous.is_a?(String) && !previous.empty? && previous != challenge_id
            redis.del("challenge:#{previous}")
            previous
          end
        end
      end

      # Deletes the account's live challenge (a passed or exhausted
      # challenge) and clears the tracking key when it still names
      # `challenge_id`.
      def self.clear_active_challenge(account_id : String, challenge_id : String) : Nil
        Facet::Redis.with_client do |redis|
          key = "#{CHALLENGE_ACTIVE_PREFIX}#{account_id}"
          current = redis.get(key)
          redis.del(key) if current.is_a?(String) && current == challenge_id
          redis.del("challenge:#{challenge_id}")
        end
      end

      # Deletes the account's live challenge and its tracking key. Called by
      # credential revocation after a password write.
      def self.clear_account_challenges(account_id : String) : Nil
        Facet::Redis.with_client do |redis|
          key = "#{CHALLENGE_ACTIVE_PREFIX}#{account_id}"
          current = redis.get(key)
          redis.del("challenge:#{current}") if current.is_a?(String) && !current.empty?
          redis.del(key)
        end
      end

      # Redis key prefix for the per-account password-reset request cooldown.
      PASSWORD_RESET_ACCOUNT_PREFIX = "pwd_reset:account:"
      # Redis key prefix for the per-IP password-reset request cooldown.
      PASSWORD_RESET_IP_PREFIX = "pwd_reset:ip:"

      # Atomically claims the per-account password-reset cooldown. Returns
      # true when the claim wins (no live cooldown), false when a request
      # already ran inside the window. `SET … NX EX` is one atomic Redis
      # command, so concurrent requests cannot both claim.
      def self.claim_password_reset_account(account_id : String, window_s : Int32) : Bool
        claim_cooldown("#{PASSWORD_RESET_ACCOUNT_PREFIX}#{account_id}", window_s)
      end

      # Atomically claims the per-IP password-reset cooldown. A missing IP
      # fails open (same rule as the OAuth per-IP limiter): a degenerate
      # request without a socket host still gets the per-account claim.
      def self.claim_password_reset_ip(ip : String?, window_s : Int32) : Bool
        return true if ip.nil? || ip.empty?
        claim_cooldown("#{PASSWORD_RESET_IP_PREFIX}#{ip}", window_s)
      end

      # One atomic cooldown claim. A non-positive window disables the guard.
      private def self.claim_cooldown(key : String, window_s : Int32) : Bool
        return true if window_s <= 0
        Facet::Redis.with_client do |redis|
          redis.set(key, "1", ex: window_s, nx: true) == "OK"
        end
      end
    end
  end
end
