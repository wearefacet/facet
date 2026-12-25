# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "json"
require "../util/script_helpers"
require "../error"
require "../secrets/store"
require "./policy"
require "./roles"
require "./redis_script"
require "./login_throttle"
require "./login_timing"

module Facet
  module IAM
    # Handles the login flow: auth-mode gate → lockout check → password
    # verify → role resolve → MFA gate.
    module Login
      Log = ::Log.for("facet.iam.login")
      # Result of a login attempt.
      #
      # - `TokensEmitted(Result)` — password correct, MFA not needed; tokens are ready.
      # - `MFARequired(Challenge)` — password correct, but MFA challenge needed.
      # - `Error` — invalid credentials, lockout, etc.
      # - `PasswordChangeRequired` — password correct, but must be changed before proceeding.

      record PasswordChangeRequired,
        change_token : String

      record MFARequired,
        challenge_id : String

      record EnrollmentRequired,
        enroll_token : String,
        secret : String,
        otpauth_uri : String

      record TokensEmitted,
        result : TokenEmitter::Result

      # Maximum failed password attempts before lockout.
      MAX_PWD_ATTEMPTS = 10

      # Per-IP maximum failed password attempts before lockout.
      MAX_IP_ATTEMPTS = 20

      # Maximum MFA challenges an account may open in the window before the
      # login locks it out (see `create_mfa_challenge`).
      MAX_CHALLENGE_ISSUES = 5

      # MFA challenge lifetime (seconds). Shared with the active-challenge
      # tracking key.
      CHALLENGE_TTL = 300

      # Attempts to authenticate an account.
      #
      # * `db` — database connection
      # * `email` — the account's email (will be normalized — lowercased and stripped)
      # * `password` — the password to verify
      # * `cookie` — whether to set cookies (vs. returning tokens in body)
      # * `role` — optional explicit role to use; falls back to default_role or first assigned
      # * `ip` — client IP (for attempt counting)
      # * `user_agent` — client account agent (for session metadata)
      def self.call(
        db : DB::Connection,
        email : String,
        password : String,
        cookie : Bool = true,
        role : String? = nil,
        ip : String? = nil,
        user_agent : String? = nil,
      ) : TokensEmitted | MFARequired | EnrollmentRequired | PasswordChangeRequired | Facet::ServiceError
        # 0. Authentication mode. Under `oidc_only` the password path is a
        # server boundary, not a UI state: the route refuses before any
        # credential work (no bcrypt burn, no attempt counters), and the
        # refusal lands in the audit log. The browser sees the plain error
        # body — the machine-readable reason rides the flat `meta` key.
        if Policy.oidc_only?(db)
          # No account resolved — the subject is the synthetic
          # `system:password` principal, so the event keeps the `system`
          # actioner.
          Helpers.write_login_event(db, "system:password",
            "password_login_denied",
            "Password login refused under auth mode 'oidc_only' (email: #{normalized_email(email)})",
            subject_resolved: false)
          return Facet::ServiceError.new(403, "Password login is disabled",
            meta: {"reason" => "auth_mode"})
        end

        # 1. Normalize email and look up account
        normalized = email.strip.downcase

        account = Helpers.find_account_by_email(db, normalized)
        return unknown_email_response(ip) if account.nil?

        account_id = account[:id]

        # 2. Pre-auth checks (lockout and attempt thresholds)
        pre_result = pre_auth_checks(db, account_id, ip)
        return pre_result if pre_result.is_a?(Facet::ServiceError)

        # 3. Verify password against the `password` slot. The returned
        # version is the one read with the hash, so a concurrent password
        # write cannot make this login mint a session under the new
        # version. `nil` (missing slot or mismatch) takes the
        # invalid-credentials path — the missing-slot path burns a dummy
        # bcrypt comparison, so an unknown account and a wrong password
        # cost the same time.
        doc_ref = "iam.Account.#{account_id}"
        verify_started = Time.instant
        password_version = Secrets.verify_version(db, doc_ref, "password", password)
        # Fold the real bcrypt cost into the timing average the unknown-email
        # path sleeps for, so the equalizer tracks the configured cost.
        LoginTiming.record_verify(Time.instant - verify_started)
        unless password_version
          attempts = LoginThrottle.increment_pwd_attempts(account_id)
          LoginThrottle.increment_ip_attempts(ip) if ip
          remaining = (MAX_PWD_ATTEMPTS - attempts).clamp(0, MAX_PWD_ATTEMPTS)
          # Only the lockout writes a LoginEvent row (B-138) — per-attempt
          # rows would flood the event log. This log line is the per-attempt
          # audit record: account, client IP, remaining attempts.
          Log.warn do
            from = ip ? ", ip=#{ip}" : ""
            "Failed password attempt (account_id=#{account_id}#{from}, remaining=#{remaining})"
          end
          return Facet::ServiceError.new(401, "Invalid credentials",
            meta: {"remaining_attempts" => remaining.to_s})
        end

        # 3-bis. Status and service-account gates run AFTER verification so
        # an unauthenticated probe cannot distinguish a disabled, suspended,
        # or service account from a wrong password.
        if error = account_gate_error(account)
          return error
        end

        LoginThrottle.reset_pwd_attempts(account_id, ip)

        # 4. Check if password must be changed before proceeding. Issue a
        # one-shot token so the change-password route can authorize the
        # bootstrap without requiring a session.
        if account[:must_change_pw]
          token = PwdChangeToken.create_pwd_change_token(account_id, Policy.change_password_expiration(db))
          return PasswordChangeRequired.new(change_token: token)
        end

        # 5. Resolve and verify role
        role_result = resolve_and_verify_role(db, account[:roles], role, account[:default_role])
        return role_result if role_result.is_a?(Facet::ServiceError)
        resolved_role = role_result.as(String)

        # 6. MFA gate, or emit tokens
        finish_login(db, account, resolved_role, cookie, user_agent, ip, password_version)
      end

      # ── Private ──────────────────────────────────────────────────

      # Refuses a disabled, suspended, or service account after the password
      # verifies. Runs after verification so an unauthenticated probe cannot
      # distinguish these shapes from a wrong password.
      private def self.account_gate_error(account : Helpers::AccountRow) : Facet::ServiceError?
        if account[:status] != "active" && account[:status] != "pending"
          return Facet::ServiceError.new(403, "Account is #{account[:status]}")
        end
        if account[:service_account]
          return Facet::ServiceError.new(403, "Service accounts cannot use password login")
        end
        nil
      end

      # Handles an unknown-email login attempt: count it against the IP, sleep
      # for the calibrated bcrypt-equivalent delay (no CPU burn, no timing
      # oracle), and answer the same 401 shape — including
      # `remaining_attempts` — the wrong-password path returns. Once the
      # attempt window is full it answers the same 429 the known-account
      # lockout returns, so neither the status nor the body reveals account
      # existence.
      private def self.unknown_email_response(ip : String?) : Facet::ServiceError
        if ip && LoginThrottle.get_ip_attempts(ip) >= MAX_PWD_ATTEMPTS
          return Facet::ServiceError.new(429, "Too many attempts. Try again later.")
        end
        ip_attempts = ip ? LoginThrottle.increment_ip_attempts(ip) : 0
        LoginTiming.sleep_like_verify
        remaining = (MAX_PWD_ATTEMPTS - ip_attempts).clamp(0, MAX_PWD_ATTEMPTS)
        Facet::ServiceError.new(401, "Invalid credentials",
          meta: {"remaining_attempts" => remaining.to_s})
      end

      # Runs the MFA gate and, when no gate holds the login, emits tokens.
      #
      # Under `always` enforcement an un-enrolled account is held at the
      # enrollment step: `MFA.setup` stores the provisional secret, and
      # tokens are issued only after `Enroll.verify` confirms a code. That
      # branch sits before the challenge check — an un-enrolled account has
      # no secret to challenge against.
      private def self.finish_login(
        db : DB::Connection,
        account : NamedTuple(id: String, email: String, display_name: String, roles: Array(String), default_role: String?, status: String, service_account: Bool, must_change_pw: Bool, mfa_enabled: Bool),
        resolved_role : String,
        cookie : Bool,
        user_agent : String?,
        ip : String?,
        password_version : Int32,
      ) : TokensEmitted | MFARequired | EnrollmentRequired | Facet::ServiceError
        account_id = account[:id]

        if enroll_gate_active?(db, account[:mfa_enabled])
          # Reuse the pending secret a previous login already minted —
          # re-minting would invalidate the QR code the account already
          # received (B-300). Mint only when the slot is empty: a deliberate
          # reset (`MFA.disable`) clears it, so the next login starts fresh.
          setup = pending_setup(db, account_id, account[:email]) ||
                  MFA.setup(db, account_id, account[:email])
          return setup if setup.is_a?(Facet::ServiceError)

          enroll_token = EnrollToken.create_enroll_token(account_id, resolved_role, cookie,
            user_agent: user_agent, ip: ip, password_version: password_version)
          return EnrollmentRequired.new(
            enroll_token: enroll_token,
            secret: setup.secret,
            otpauth_uri: setup.otpauth_uri,
          )
        end

        if mfa_gate_active?(db, account[:mfa_enabled])
          challenge_id = create_mfa_challenge(db, account_id, resolved_role, cookie, user_agent, ip, password_version)
          return challenge_id if challenge_id.is_a?(Facet::ServiceError)
          return MFARequired.new(challenge_id: challenge_id)
        end

        # Any full login that issues tokens completes the bootstrap: the
        # status flip is idempotent (a no-op patch is a success), so it only
        # writes when the account is still `pending`.
        if account[:status] == "pending"
          AccountPatch.call(db, account_id, {"status" => JSON::Any.new("active")})
        end

        emit_result = emit_tokens(db, account_id, resolved_role, cookie, user_agent, ip, password_version)
        return emit_result if emit_result.is_a?(Facet::ServiceError)

        Helpers.write_login_event(db, account_id, "login", "Role: #{resolved_role}")
        TokensEmitted.new(result: emit_result)
      end

      # Reveals the pending enrollment secret an earlier login stored in the
      # sealed `mfa` slot. Returns `nil` when the slot is empty — no pending
      # enrollment, mint a fresh secret.
      private def self.pending_setup(
        db : DB::Connection,
        account_id : String,
        account_name : String,
      ) : MFA::SetupResult?
        secret = Secrets.reveal(db, "iam.Account.#{account_id}", "mfa")
        return nil if secret.nil?

        MFA::SetupResult.new(
          secret: secret,
          otpauth_uri: TOTP.otpauth_uri(secret, account_name, Config.mfa.totp.issuer),
        )
      end

      # Checks password attempt thresholds and returns an Error if exceeded.
      private def self.check_attempt_thresholds(db : DB::Connection, account_id : String, ip : String?) : Facet::ServiceError?
        pwd_count = LoginThrottle.get_pwd_attempts(account_id)
        if pwd_count >= MAX_PWD_ATTEMPTS
          LoginThrottle.set_lockout(account_id)
          Helpers.write_login_event(db, account_id, "lockout", "Password attempt limit reached")
          return Facet::ServiceError.new(429, "Too many attempts. Try again later.")
        end

        ip_count = ip ? LoginThrottle.get_ip_attempts(ip) : 0
        if ip_count >= MAX_IP_ATTEMPTS
          return Facet::ServiceError.new(429, "Too many attempts. Try again later.")
        end

        nil
      end

      # Checks lockout and attempt thresholds before password verification.
      # Account status and service-account gates run after verification (see
      # `call`) so they cannot act as an unauthenticated enumeration oracle.
      private def self.pre_auth_checks(db : DB::Connection, account_id : String, ip : String?) : Facet::ServiceError?
        if LoginThrottle.locked_out?(account_id)
          return Facet::ServiceError.new(429, "Too many attempts. Try again later.")
        end

        check_attempt_thresholds(db, account_id, ip)
      end

      # Resolves the active role and verifies the role document exists.
      #
      # An explicit election the account does not hold is a hard refusal.
      # A roleless account with no explicit election runs under the anonymous
      # role instead (B-120) — it can authenticate, so it must be able to
      # connect; the frontend renders the no-role screen from the emitted
      # `available_roles` / `active_role` pair.
      private def self.resolve_and_verify_role(db : DB::Connection, assigned_roles : Array(String), explicit_role : String?, default_role : String?) : String | Facet::ServiceError
        resolved = resolve_role(assigned_roles, explicit_role, default_role)
        if resolved.nil?
          if explicit_role
            # Explicit election the account does not hold — keep the original
            # message split: no roles at all vs. a role the account lacks.
            if assigned_roles.empty?
              return Facet::ServiceError.new(403, "No role assigned")
            end
            return Facet::ServiceError.new(403, "Role '#{explicit_role}' is not assigned to this account")
          end
          resolved = ANONYMOUS_ROLE_ID
        end

        role_doc = Helpers.find_role_content(db, resolved)
        return Facet::ServiceError.new(403, "Role not found or disabled") if role_doc.nil?

        resolved
      end

      # Returns true if MFA is applicable for the current auth context.
      # `mfa_enabled` is the account document field — the single source of
      # truth (nothing reads MFA state from the secret store). The factor
      # type comes from the effective policy (`IAM::Policy`): `none` never
      # challenges — enrolled accounts keep their factor data, and
      # re-enabling the type reactivates it on the next login.
      private def self.mfa_gate_active?(db : DB::Connection, mfa_enabled : Bool) : Bool
        Policy.mfa_type(db) == "totp" && mfa_enabled
      end

      # Returns true when the login must be held at the enrollment step.
      # The predicate lives on `IAM::Policy` — the first-credential bootstrap
      # (the invite-link confirm) reads the same gate (B-141).
      private def self.enroll_gate_active?(db : DB::Connection, mfa_enabled : Bool) : Bool
        Policy.enroll_hold?(db, mfa_enabled)
      end

      # The audit form of a submitted email: lowercased, stripped, and
      # bounded so a hostile body cannot flood the details field.
      private def self.normalized_email(email : String) : String
        value = email.strip.downcase
        value = value[0, 254] if value.size > 254
        value
      end

      # Resolves the active role: explicit → default_role → first assigned.
      private def self.resolve_role(assigned_roles : Array(String), explicit : String?, default_role : String? = nil) : String?
        if explicit
          return explicit if assigned_roles.includes?(explicit)
          return nil
        end

        if default_role && assigned_roles.includes?(default_role)
          return default_role
        end

        assigned_roles.first?
      end

      # Creates an MFA challenge in Redis.
      #
      # Two guards keep parallel challenges from multiplying the guess
      # budget: an account holds at most one live challenge (a new login
      # replaces the previous one), and a per-account counter caps the number
      # of challenges opened in the window (`MAX_CHALLENGE_ISSUES`). Once the
      # cap is reached the login refuses with 429 and sets the lockout — the
      # same lockout the challenge limiter raises on exhaustion.
      private def self.create_mfa_challenge(
        db : DB::Connection,
        account_id : String,
        active_role : String,
        cookie_requested : Bool,
        user_agent : String?,
        ip : String?,
        password_version : Int32,
      ) : String | Facet::ServiceError
        if LoginThrottle.get_challenge_issues(account_id) >= MAX_CHALLENGE_ISSUES
          LoginThrottle.set_lockout(account_id)
          Helpers.write_login_event(db, account_id, "lockout", "Too many MFA challenges opened")
          return Facet::ServiceError.new(429, "Too many attempts. Try again later.")
        end

        challenge_id = Util::ScriptHelpers.ulid
        fields = [
          "account_id", account_id,
          "active_role", active_role,
          "type", "totp",
          "cookie_requested", cookie_requested.to_s,
          "attempts_remaining", "5",
          "user_agent", user_agent || "",
          "ip", ip || "",
          "password_version", password_version.to_s,
        ]
        Facet::Redis.with_client do |redis|
          Facet::Redis::Script.write_hash_with_ttl(redis,
            "challenge:#{challenge_id}", CHALLENGE_TTL, fields)
        end
        LoginThrottle.increment_challenge_issues(account_id)
        # Only one live challenge per account: the previous one dies now, so a
        # stale challenge cannot be answered in parallel.
        LoginThrottle.track_active_challenge(account_id, challenge_id, CHALLENGE_TTL)
        challenge_id
      end

      # Emits tokens after successful authentication (no MFA needed).
      private def self.emit_tokens(
        db : DB::Connection,
        account_id : String,
        active_role : String,
        cookie : Bool,
        user_agent : String?,
        ip : String?,
        password_version : Int32?,
      ) : TokenEmitter::Result | Facet::ServiceError
        SessionEmit.call(db, account_id, active_role, cookie,
          user_agent: user_agent, ip: ip, password_version: password_version)
      end
    end
  end
end
