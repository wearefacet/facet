# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# Runs `MFA.verify` on a fresh standalone connection so the fiber can block on
# a pending-secret row lock without holding a connection from the suite pool.
private def mfa_verify_with_new_connection(
  account_id : String,
  code : String,
) : Facet::IAM::MFA::VerifyResult | Facet::ServiceError
  pool = DB.open(ENV.fetch("DATABASE_URL"))
  conn = pool.checkout
  conn.auto_release = false
  begin
    conn.exec("SET statement_timeout = 0")
    Facet::IAM::MFA.verify(conn, account_id, code)
  ensure
    conn.release
    pool.close
  end
end

private def mfa_receive_verify_outcome(
  done : Channel(Facet::IAM::MFA::VerifyResult | Facet::ServiceError | Exception),
) : Facet::IAM::MFA::VerifyResult | Facet::ServiceError | Exception?
  outcome : Facet::IAM::MFA::VerifyResult | Facet::ServiceError | Exception? = nil
  select
  when outcome = done.receive
  when timeout 20.seconds
  end
  outcome
end

describe Facet::IAM::MFA, tags: ["db", "redis"] do
  before_each do
    redis_cleanup
  end

  after_each do
    redis_cleanup
  end

  describe ".setup" do
    it "generates a provisional secret and returns setup result" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        result = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        result.should be_a(Facet::IAM::MFA::SetupResult)
        setup = result.as(Facet::IAM::MFA::SetupResult)
        setup.secret.should match(/^[A-Z2-7]+$/)
        setup.secret.size.should eq(32)
        setup.otpauth_uri.should start_with("otpauth://totp/")
        setup.otpauth_uri.should contain("secret=#{setup.secret}")

        # Verify it was stored provisionally: a sealed slot write only —
        # the document field stays untouched, the payload is NOT plaintext.
        row = db.query_one?("SELECT mode, value FROM secrets WHERE domain = 'iam' AND doc_type = 'Account' AND doc_id = $1 AND slot = 'mfa'",
          account_id, as: {String, String})
        row.should_not be_nil
        mode, payload = row.not_nil!
        mode.should eq("sealed")
        payload.should start_with("gcm-v1.")
        payload.should_not contain(setup.secret)
        Facet::Secrets::Codec.open(payload, "iam.Account.#{account_id}", "mfa").should eq(setup.secret)

        content = db.query_one("SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          account_id, as: JSON::Any)
        content["mfa_enabled"].as_bool.should be_false
      end
    end

    it "returns a SetupResult when the effective MFA type is totp" do
      with_db do |db|
        account_id = create_test_account(db)
        result = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        result.should be_a(Facet::IAM::MFA::SetupResult)
      end
    end

    it "refuses with 422 when the policy type is none" do
      with_db do |db|
        ensure_settings_doc(db)
        pin_settings(db, %({"iam": {"mfa": {"type": "none"}}}))
        account_id = create_test_account(db)

        result = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should eq("MFA is disabled on this server")
      end
    ensure
      Facet::SystemSettings.reset_cache!
    end
  end

  describe ".verify" do
    it "verifies a valid TOTP code and enables MFA" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        # Setup MFA
        setup = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        setup.should be_a(Facet::IAM::MFA::SetupResult)
        secret = setup.as(Facet::IAM::MFA::SetupResult).secret

        # Generate a valid code
        code = Facet::IAM::TOTP.generate(secret)

        # Verify
        result = Facet::IAM::MFA.verify(db, account_id, code)
        result.should be_a(Facet::IAM::MFA::VerifyResult)

        # The success mints the single-use backup codes shown once.
        codes = result.as(Facet::IAM::MFA::VerifyResult).backup_codes
        codes.size.should eq(Facet::IAM::BackupCodes::COUNT)
        Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)

        # Check the account document field is now enabled
        content = db.query_one("SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          account_id, as: JSON::Any)
        content["mfa_enabled"].as_bool.should be_true
      end
    end

    it "rejects an invalid code" do
      with_db do |db|
        account_id = create_test_account(db)

        Facet::IAM::MFA.setup(db, account_id, "test@example.com")

        result = Facet::IAM::MFA.verify(db, account_id, "000000")
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(401)
        err.message.should eq("Invalid code")
      end
    end

    it "returns error when no MFA secret is configured" do
      with_db do |db|
        account_id = create_test_account(db)

        result = Facet::IAM::MFA.verify(db, account_id, "123456")
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.message.should eq("No MFA secret configured. Run setup first.")
      end
    end

    it "writes an mfa_enabled event on success" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        setup = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        secret = setup.as(Facet::IAM::MFA::SetupResult).secret
        code = Facet::IAM::TOTP.generate(secret)

        Facet::IAM::MFA.verify(db, account_id, code)

        events = db.query_all(
          "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' AND deleted_at IS NULL",
          as: JSON::Any
        )
        events.any? { |e| e["event"]?.try(&.as_s) == "mfa_enabled" }.should be_true
      end
    end
    it "rejects a replayed code via atomic step check" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        setup = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        setup.should be_a(Facet::IAM::MFA::SetupResult)
        secret = setup.as(Facet::IAM::MFA::SetupResult).secret

        code = Facet::IAM::TOTP.generate(secret)

        # First verify succeeds and advances last_totp_step.
        result1 = Facet::IAM::MFA.verify(db, account_id, code)
        result1.should be_a(Facet::IAM::MFA::VerifyResult)

        # Re-presenting the same code is rejected as a replay.
        result2 = Facet::IAM::MFA.verify(db, account_id, code)
        result2.should be_a(Facet::ServiceError)
        err = result2.as(Facet::ServiceError)
        err.status.should eq(401)
        err.message.should eq("Code already used")
      end
    end

    it "rate-limits after 5 invalid attempts" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        Facet::IAM::MFA.setup(db, account_id, "test@example.com")

        # First 4 attempts return 401 "Invalid code".
        4.times do
          result = Facet::IAM::MFA.verify(db, account_id, "000000")
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(401)
          err.message.should eq("Invalid code")
        end

        # 5th attempt exhausts the counter and returns 429.
        result5 = Facet::IAM::MFA.verify(db, account_id, "000000")
        result5.should be_a(Facet::ServiceError)
        err5 = result5.as(Facet::ServiceError)
        err5.status.should eq(429)
        err5.message.should contain("Too many attempts")

        # Subsequent calls are short-circuited by the brute-force guard.
        result6 = Facet::IAM::MFA.verify(db, account_id, "000000")
        result6.should be_a(Facet::ServiceError)
        err6 = result6.as(Facet::ServiceError)
        err6.status.should eq(429)
      end
    end

    it "resets the attempt counter on success" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        setup = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        secret = setup.as(Facet::IAM::MFA::SetupResult).secret

        # Burn 2 attempts.
        2.times { Facet::IAM::MFA.verify(db, account_id, "000000") }

        Facet::IAM::LoginThrottle.get_mfa_verify_attempts(account_id).should eq(2)

        # A successful verify resets the counter.
        code = Facet::IAM::TOTP.generate(secret)
        Facet::IAM::MFA.verify(db, account_id, code).should be_a(Facet::IAM::MFA::VerifyResult)
        Facet::IAM::LoginThrottle.get_mfa_verify_attempts(account_id).should eq(0)
      end
    end
  end

  describe ".verify pending enrollment" do
    it "rejects a duplicate verify and keeps the first request's backup codes" do
      with_db do |db|
        account_id = create_test_account(db, email: "mfa-pending-replay@example.com", mfa_enabled: true)
        doc_ref = "iam.Account.#{account_id}"
        old_secret = Facet::IAM::TOTP.generate_secret
        Facet::Secrets.set(db, doc_ref, "mfa", old_secret,
          mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
        Facet::IAM::AuthState.try_advance_totp_step(db, doc_ref, 0_i64)
        old_codes = Facet::IAM::BackupCodes.generate(db, account_id).codes

        setup = Facet::IAM::MFA.setup(db, account_id, "mfa-pending-replay@example.com")
        setup.should be_a(Facet::IAM::MFA::SetupResult)
        pending_secret = setup.as(Facet::IAM::MFA::SetupResult).secret
        code = Facet::IAM::TOTP.generate(pending_secret)

        first = Facet::IAM::MFA.verify(db, account_id, code)
        first.should be_a(Facet::IAM::MFA::VerifyResult)
        codes = first.as(Facet::IAM::MFA::VerifyResult).backup_codes
        codes.size.should eq(Facet::IAM::BackupCodes::COUNT)

        replay = Facet::IAM::MFA.verify(db, account_id, code)
        replay.should be_a(Facet::ServiceError)
        replay.as(Facet::ServiceError).status.should eq(401)

        Facet::Secrets.reveal(db, doc_ref, "mfa").should eq(pending_secret)
        Facet::Secrets.reveal(db, doc_ref, "mfa_pending").should be_nil
        Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)
        Facet::IAM::BackupCodes.consume(db, account_id, codes.first).should be_true
        Facet::IAM::BackupCodes.consume(db, account_id, old_codes.first).should be_false
      end
    end

    it "serializes concurrent verifies of a pending secret and keeps the winner's codes" do
      account_id = ""
      doc_ref = ""
      pending_secret = ""
      code = ""
      old_codes = [] of String

      with_db do |db|
        account_id = create_test_account(db, email: "mfa-pending-race@example.com", mfa_enabled: true)
        doc_ref = "iam.Account.#{account_id}"
        old_secret = Facet::IAM::TOTP.generate_secret
        Facet::Secrets.set(db, doc_ref, "mfa", old_secret,
          mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
        Facet::IAM::AuthState.try_advance_totp_step(db, doc_ref, 0_i64)
        old_codes = Facet::IAM::BackupCodes.generate(db, account_id).codes

        setup = Facet::IAM::MFA.setup(db, account_id, "mfa-pending-race@example.com")
        setup.should be_a(Facet::IAM::MFA::SetupResult)
        pending_secret = setup.as(Facet::IAM::MFA::SetupResult).secret
        code = Facet::IAM::TOTP.generate(pending_secret)
      end

      done = Channel(Facet::IAM::MFA::VerifyResult | Facet::ServiceError | Exception).new(2)
      outcomes = [] of Facet::IAM::MFA::VerifyResult | Facet::ServiceError | Exception
      racer_pool = DB.open(ENV.fetch("DATABASE_URL"))
      racer = racer_pool.checkout

      begin
        # Hold the pending row so both verifies line up on its lock before
        # either can read and promote the seed.
        racer.exec("SET statement_timeout = 0")
        racer.exec("BEGIN")
        racer.query_one(
          "SELECT 1 FROM secrets WHERE domain = 'iam' AND doc_type = 'Account' " \
          "AND doc_id = $1 AND slot = 'mfa_pending' FOR UPDATE",
          account_id, as: Int32)

        2.times do
          spawn do
            outcome = begin
              mfa_verify_with_new_connection(account_id, code)
            rescue ex
              ex
            end
            done.send(outcome)
          end
        end

        deadline = Time.utc + 10.seconds
        loop do
          waiters = racer.query_one(
            "SELECT count(*) FROM pg_locks WHERE NOT granted AND locktype IN ('transactionid', 'tuple')",
            as: Int64)
          break if waiters >= 2
          if Time.utc >= deadline
            fail "concurrent MFA verifies never reached the pending-secret lock"
          end
          sleep 10.milliseconds
        end

        racer.exec("ROLLBACK")
      ensure
        begin
          racer.exec("ROLLBACK")
        rescue
          nil
        end
        # Drain both outcomes even after a failure so the spawned fibers
        # finish before the example returns.
        2.times do
          if outcome = mfa_receive_verify_outcome(done)
            outcomes << outcome
          end
        end
        racer.release
        racer_pool.close
      end

      outcomes.size.should eq(2)
      winner : Facet::IAM::MFA::VerifyResult? = nil
      loser : Facet::ServiceError? = nil
      exceptions = [] of Exception
      outcomes.each do |outcome|
        case outcome
        when Exception
          exceptions << outcome
        when Facet::IAM::MFA::VerifyResult
          winner = outcome
        else
          loser = outcome
        end
      end
      exceptions.should be_empty
      winner.should_not be_nil
      loser.should_not be_nil
      loser.not_nil!.status.should eq(401)

      with_db do |db|
        Facet::Secrets.reveal(db, doc_ref, "mfa").should eq(pending_secret)
        Facet::Secrets.reveal(db, doc_ref, "mfa_pending").should be_nil
        Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)
        winner.not_nil!.backup_codes.each do |backup_code|
          Facet::IAM::BackupCodes.consume(db, account_id, backup_code).should be_true
        end
        Facet::IAM::BackupCodes.consume(db, account_id, old_codes.first).should be_false
      end
    end
  end

  describe ".disable" do
    it "disables MFA and writes an event" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: true)
        doc_ref = "iam.Account.#{account_id}"

        # First enable MFA
        Facet::Secrets.set(db, doc_ref, "mfa", "SECRET",
          mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
        Facet::IAM::AuthState.try_advance_totp_step(db, doc_ref, 100_i64)

        Facet::IAM::MFA.disable(db, account_id)

        slot = db.query_one?("SELECT 1 FROM secrets WHERE domain = 'iam' AND doc_type = 'Account' AND doc_id = $1 AND slot = 'mfa'",
          account_id, as: Int32)
        slot.should be_nil
        step = db.query_one?("SELECT last_totp_step FROM auth_state WHERE domain = 'iam' AND doc_type = 'Account' AND doc_id = $1",
          account_id, as: Int64?)
        step.should be_nil
        content = db.query_one("SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          account_id, as: JSON::Any)
        content["mfa_enabled"].as_bool.should be_false

        events = db.query_all(
          "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' AND deleted_at IS NULL",
          as: JSON::Any
        )
        events.any? { |e| e["event"]?.try(&.as_s) == "mfa_disabled" }.should be_true
      end
    end

    it "deletes the backup codes with the rest of the MFA state" do
      with_db do |db|
        account_id = create_test_account(db, mfa_enabled: false)

        setup = Facet::IAM::MFA.setup(db, account_id, "test@example.com")
        secret = setup.as(Facet::IAM::MFA::SetupResult).secret
        Facet::IAM::MFA.verify(db, account_id, Facet::IAM::TOTP.generate(secret))
        Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)

        Facet::IAM::MFA.disable(db, account_id)

        Facet::IAM::BackupCodes.remaining(db, account_id).should eq(0)
      end
    end
  end
end
