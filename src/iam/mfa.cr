# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "redis"
require "../database"
require "../error"
require "../secrets/store"
require "./auth_state"
require "./policy"

module Facet
  module IAM
    # Handles MFA enrollment, verification, and disable.
    #
    # The active TOTP seed lives in the `mfa` slot of the account's secret
    # store row (mode `sealed`, `meta.mfa_type = "totp"`) — encrypted at
    # rest. A replacement enrollment for an already-active account lives in
    # the `mfa_pending` slot until its code verifies, so the current
    # enrollment stays usable until the new one is confirmed. The
    # `mfa_enabled` flag is the account document field; it flips through
    # `AccountPatch` so the change is event-sourced like any other content.
    module MFA
      # Maximum invalid TOTP attempts before the enroll-verify endpoint returns 429.
      # Matches the login-challenge limiter (5 attempts).
      MFA_VERIFY_ATTEMPTS = 5

      # Maximum recent-confirmation attempts (password or active MFA code)
      # per window on MFA management routes before they answer 429. Matches
      # the verify and login-challenge limiter (5 attempts).
      MFA_CONFIRM_ATTEMPTS = 5

      # Secret-store slots: the active enrollment and a replacement waiting
      # for its first verified code.
      MFA_SLOT     = "mfa"
      PENDING_SLOT = "mfa_pending"

      record SetupResult,
        secret : String,
        otpauth_uri : String

      record VerifyResult,
        backup_codes : Array(String)

      # Verifies a recent confirmation of the account holder's identity for
      # MFA management: the current password or a code from the active MFA
      # enrollment (TOTP or single-use backup code). Returns `nil` on
      # success, a 403 `ServiceError` when the caller supplied no
      # confirmation or the confirmation is wrong, or a 429 `ServiceError`
      # when the shared per-account attempt limit is reached. Each request
      # reserves an attempt atomically before either credential check, so
      # parallel requests cannot all pass the limit check and then test
      # different credentials; a successful confirmation resets the counter.
      def self.confirm_recent(
        db : DB::Connection,
        account_id : String,
        password : String?,
        mfa_code : String?,
      ) : Facet::ServiceError?
        password = nil if password.try(&.empty?)
        mfa_code = nil if mfa_code.try(&.empty?)
        if password.nil? && mfa_code.nil?
          return Facet::ServiceError.new(403, "Recent password or MFA confirmation is required")
        end

        reserved = LoginThrottle.reserve_mfa_confirm_attempt(account_id, MFA_CONFIRM_ATTEMPTS)
        if reserved.nil?
          return Facet::ServiceError.new(429, "Too many attempts. Please try again later.")
        end

        doc_ref = "iam.Account.#{account_id}"
        if confirmation_matches?(db, account_id, doc_ref, password, mfa_code)
          LoginThrottle.reset_mfa_confirm_attempts(account_id)
          return nil
        end

        if reserved >= MFA_CONFIRM_ATTEMPTS
          return Facet::ServiceError.new(429, "Too many attempts. Please try again later.")
        end
        Facet::ServiceError.new(403, "Recent confirmation is invalid")
      end

      # True when either supplied credential matches: the current password or
      # a code from the active MFA enrollment.
      private def self.confirmation_matches?(
        db : DB::Connection,
        account_id : String,
        doc_ref : String,
        password : String?,
        mfa_code : String?,
      ) : Bool
        if (pw = password) && Secrets.verify(db, doc_ref, "password", pw) == true
          return true
        end
        if (code = mfa_code) && confirm_active_mfa?(db, account_id, doc_ref, code)
          return true
        end
        false
      end

      # True when `code` matches the active TOTP enrollment or consumes one
      # of the account's single-use backup codes. A non-enrolled account has
      # no active MFA factor to confirm against. A TOTP code consumes its
      # accepted time step atomically, so the same code cannot confirm a
      # second request.
      private def self.confirm_active_mfa?(
        db : DB::Connection,
        account_id : String,
        doc_ref : String,
        code : String,
      ) : Bool
        account = Helpers.find_account_by_id(db, account_id)
        return false unless account && account[:mfa_enabled]

        if secret = Secrets.reveal(db, doc_ref, MFA_SLOT)
          step = TOTP.validate(secret, code, window: Config.mfa.totp.window)
          if step
            return AuthState.try_advance_totp_step(db, doc_ref, step)
          end
        end

        BackupCodes.consume(db, account_id, code)
      end

      # ── Setup (provisional) ──────────────────────────────────────────

      # Generates a provisional TOTP secret and stores it. For an active
      # enrollment, the replacement seed waits in `mfa_pending` until `verify`
      # confirms it; the active `mfa` seed stays valid until then.
      # Does NOT enable MFA — that happens after `verify` confirms the secret
      # round-trips.
      #
      # Returns a `SetupResult` with the base32 secret and `otpauth://` URI.
      #
      # Refuses when the effective policy turns MFA off (`iam.mfa.type:
      # none`) — the whole factor is unavailable, not just the login gates
      # (`422`; the type gate used to read the config boolean and answer
      # `403`).
      def self.setup(
        db : DB::Connection,
        account_id : String,
        account_name : String,
      ) : SetupResult | Facet::ServiceError
        unless Policy.mfa_type(db) == "totp"
          return Facet::ServiceError.new(422, "MFA is disabled on this server")
        end

        secret = TOTP.generate_secret
        uri = TOTP.otpauth_uri(secret, account_name, Config.mfa.totp.issuer)

        doc_ref = "iam.Account.#{account_id}"
        account = Helpers.find_account_by_id(db, account_id)
        active_enrollment = false
        if acct = account
          active_enrollment = acct[:mfa_enabled] && !Secrets.reveal(db, doc_ref, MFA_SLOT).nil?
        end

        # Replace an active enrollment only through the pending slot: the
        # current secret keeps working until `verify` accepts the new code.
        # An un-enrolled account (including the enroll-at-login provisional
        # secret) writes the `mfa` slot directly.
        slot = active_enrollment ? PENDING_SLOT : MFA_SLOT
        Secrets.set(db, doc_ref, slot, secret,
          mode: "sealed", set_by: account_id, meta: {"mfa_type" => "totp"})
        Secrets.clear(db, doc_ref, PENDING_SLOT) unless active_enrollment

        SetupResult.new(secret: secret, otpauth_uri: uri)
      end

      # ── Verify (enable) ──────────────────────────────────────────────

      # Verifies a TOTP code against `mfa_pending` first, then the sealed `mfa`
      # slot, and enables MFA. A verified pending seed replaces the active
      # enrollment; a provisional seed enables MFA directly.
      #
      # The pending slot is read and promoted inside one transaction with the
      # row locked FOR UPDATE, and the backup codes are minted in that same
      # transaction. Two concurrent verifies therefore cannot both consume the
      # pending seed or rotate each other's returned backup codes.
      #
      # On success, flips the account document's `mfa_enabled` field, writes
      # a `mfa_enabled` event, and mints the account's single-use backup
      # codes — the raw codes travel in the result and are shown exactly
      # once (`VerifyResult#backup_codes`).
      #
      # Brute-force protection: a Redis-backed attempt counter
      # (`mfa_verify_attempts:{account_id}`) caps invalid tries at 5 within a
      # 5-minute window, matching the login-challenge limiter.
      def self.verify(
        db : DB::Connection,
        account_id : String,
        code : String,
      ) : VerifyResult | Facet::ServiceError
        # 1. Brute-force guard — short-circuit before TOTP computation.
        if LoginThrottle.get_mfa_verify_attempts(account_id) >= MFA_VERIFY_ATTEMPTS
          return Facet::ServiceError.new(429, "Too many attempts. Please try again later.")
        end

        doc_ref = "iam.Account.#{account_id}"
        result = Database.with_transaction(db, ignore_if_set: true) do |txn|
          verify_and_enroll(txn, account_id, doc_ref, code)
        end
        return result if result.is_a?(Facet::ServiceError)

        LoginThrottle.reset_mfa_verify_attempts(account_id)
        Helpers.write_login_event(db, account_id, "mfa_enabled")
        result
      end

      # Validates the code and commits the enrollment state change in one
      # transaction. The pending slot is locked FOR UPDATE before it is
      # revealed, so a concurrent verify waits and then falls through to the
      # active slot (where the replay guard rejects the consumed step).
      private def self.verify_and_enroll(
        txn : DB::Connection,
        account_id : String,
        doc_ref : String,
        code : String,
      ) : VerifyResult | Facet::ServiceError
        pending_secret = Secrets.reveal(txn, doc_ref, PENDING_SLOT, for_update: true)
        mfa_secret = pending_secret || Secrets.reveal(txn, doc_ref, MFA_SLOT)
        if mfa_secret.nil?
          # A missing account and a missing slot both surface as nil from
          # reveal — separate them so the status codes stay as before.
          if Helpers.find_account_by_id(txn, account_id).nil?
            return Facet::ServiceError.new(404, "Account not found")
          end
          return Facet::ServiceError.new(400, "No MFA secret configured. Run setup first.")
        end

        mfa_config = Config.mfa.totp
        step = TOTP.validate(mfa_secret, code, window: mfa_config.window)

        if step.nil?
          remaining = record_mfa_verify_failure(account_id)
          if remaining <= 0
            return Facet::ServiceError.new(429, "Too many attempts. Please try again later.")
          end
          return Facet::ServiceError.new(401, "Invalid code")
        end

        # 2. Promote a pending enrollment, or advance the replay guard for
        # the provisional secret. A pending rotation may reuse the time step
        # the active secret last consumed, so it replaces the counter instead
        # of requiring a strictly greater step.
        if pending_secret
          if error = activate_pending(txn, doc_ref, account_id, pending_secret, step)
            return error
          end
        elsif !AuthState.try_advance_totp_step(txn, doc_ref, step)
          return Facet::ServiceError.new(401, "Code already used")
        else
          patch = AccountPatch.call(txn, account_id, {"mfa_enabled" => JSON::Any.new(true)})
          return patch if patch.is_a?(Facet::ServiceError)
        end

        # 3. Mint the single-use backup codes in the same transaction — the
        # advertised self-recovery path for a lost authenticator. A fresh set
        # replaces any previous one, so a re-verified enrollment rotates the
        # codes, and no concurrent verify can rotate them afterwards.
        generated = BackupCodes.generate(txn, account_id)
        VerifyResult.new(backup_codes: generated.codes)
      end

      # Consumes the verified pending secret: promotes it to the active `mfa`
      # slot, clears the pending slot, resets the replay guard to the accepted
      # step, and flips `mfa_enabled` in the caller's transaction.
      private def self.activate_pending(
        txn : DB::Connection,
        doc_ref : String,
        account_id : String,
        secret : String,
        step : Int64,
      ) : Facet::ServiceError?
        Secrets.set(txn, doc_ref, MFA_SLOT, secret,
          mode: "sealed", set_by: account_id, meta: {"mfa_type" => "totp"})
        Secrets.clear(txn, doc_ref, PENDING_SLOT)
        AuthState.reset_totp_step(txn, doc_ref)
        AuthState.try_advance_totp_step(txn, doc_ref, step)
        patch = AccountPatch.call(txn, account_id, {"mfa_enabled" => JSON::Any.new(true)})
        patch.is_a?(Facet::ServiceError) ? patch : nil
      end

      # Records a failed MFA verify attempt and returns the remaining attempts.
      # Returns 0 when the limit has been reached (no further attempts allowed).
      private def self.record_mfa_verify_failure(account_id : String) : Int32
        count = LoginThrottle.increment_mfa_verify_attempts(account_id)
        MFA_VERIFY_ATTEMPTS - count
      end

      # ── Disable (admin recovery) ────────────────────────────────────

      # Disables MFA for an account. This is the recovery path — clears the
      # `mfa` slot, resets the TOTP step counter, deletes any backup codes,
      # and flips the account document's `mfa_enabled` field to false. The
      # account's next login is MFA-less and the frontend forces re-enrollment.
      #
      # This is RBAC-gated (admin action). The caller is responsible for
      # authorization.
      def self.disable(
        db : DB::Connection,
        account_id : String,
      ) : Facet::ServiceError?
        Database.with_transaction(db, ignore_if_set: true) do |txn|
          doc_ref = "iam.Account.#{account_id}"
          Secrets.clear(txn, doc_ref, MFA_SLOT)
          Secrets.clear(txn, doc_ref, PENDING_SLOT)
          AuthState.reset_totp_step(txn, doc_ref)
          BackupCodes.clear(txn, account_id)
          AccountPatch.call(txn, account_id, {"mfa_enabled" => JSON::Any.new(false)})
        end
        Helpers.write_login_event(db, account_id, "mfa_disabled")
        nil
      end
    end
  end
end
