# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/http/server"
require "../support/app_helper"
require "../support/oauth_helper"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"
require "../support/redis_helper"

HTTPTest.init

private def mfa_security_post(
  path : String,
  headers : HTTP::Headers,
  body : Hash(String, String),
) : HTTP::Client::Response
  headers["Content-Type"] = "application/json"
  call_api(HTTP::Request.new("POST", path, headers: headers, body: body.to_json))
end

private def mfa_security_session_token(
  account_id : String,
  role : String = "iam.Roles.admin",
  *,
  fresh : Bool = false,
) : String
  sid, _ = Facet::IAM::RedisSession.create(account_id: account_id, active_role: role)
  # Backdate the session past `MFA_FRESH_SESSION_WINDOW_S` by default, so the
  # recent-confirmation requirement applies — the default subject of this
  # spec. `fresh: true` keeps the session minted now, which the routes accept
  # as the recent authentication.
  unless fresh
    with_redis do |r|
      r.hset("session:#{sid}", "created_at",
        (Time.utc - (Facet::IAM::Routes::MFA_FRESH_SESSION_WINDOW_S + 60).seconds).to_rfc3339)
    end
  end
  payload, _ = Facet::IAM::JWT.build_access_payload(account_id, sid, role)
  Facet::IAM::JWT.sign(payload, Facet::IAM::TokenEmitter.signing_key, Facet::IAM::TokenEmitter.kid)
end

private def mfa_enabled?(db : DB::Connection, account_id : String) : Bool
  content = db.query_one(
    "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
    account_id, as: JSON::Any)
  content["mfa_enabled"].as_bool
end

# MFA management is a browser-session surface with a recent-confirmation
# requirement. The regression suite locks in finding 4 of the security
# review:
# - app tokens and API keys cannot call setup, verify, or disable;
# - an MFA code is only minted after a recent password or current MFA
#   confirmation;
# - the current enrollment and its backup codes stay active until the
#   replacement secret verifies.
describe "MFA management security", tags: ["db", "redis"] do
  around_each { |example| with_http_auth_handler(example) }

  before_each_seed_app_iam

  it "refuses app tokens on MFA setup, verify, and disable without mutating state" do
    with_db do |db|
      app_id, _ = create_test_app(db, "mfa-app-token",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, email: "mfa-app-token@example.com", password: "pw-pw-pw")
      doc_ref = "iam.Account.#{account_id}"
      headers = bearer_headers(sign_app_token(account_id, "iam.Roles.admin", app_id))

      setup = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "pw-pw-pw"})
      assert_http_status(setup, 403)
      Facet::Secrets.reveal(db, doc_ref, "mfa").should be_nil

      provisional = Facet::IAM::MFA.setup(db, account_id, "mfa-app-token@example.com")
      provisional.should be_a(Facet::IAM::MFA::SetupResult)
      secret = provisional.as(Facet::IAM::MFA::SetupResult).secret
      code = Facet::IAM::TOTP.generate(secret)

      verify = mfa_security_post("/Api/iam/mfa/totp/verify", headers,
        {"code" => code, "password" => "pw-pw-pw"})
      assert_http_status(verify, 403)
      mfa_enabled?(db, account_id).should be_false
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(0)

      # Enable through the service so the disable route reaches its channel
      # gate against a live enrollment.
      Facet::IAM::MFA.verify(db, account_id, code).should be_a(Facet::IAM::MFA::VerifyResult)
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)

      disable = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => account_id, "password" => "pw-pw-pw"})
      assert_http_status(disable, 403)
      mfa_enabled?(db, account_id).should be_true
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)
    end
  end

  it "refuses self-service API keys on MFA setup, verify, disable, and backup codes" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-key@example.com", password: "pw-pw-pw")
      doc_ref = "iam.Account.#{account_id}"
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "mfa-key")
      headers = bearer_headers(key.key)

      setup = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "pw-pw-pw"})
      assert_http_status(setup, 403)
      Facet::Secrets.reveal(db, doc_ref, "mfa").should be_nil

      provisional = Facet::IAM::MFA.setup(db, account_id, "mfa-key@example.com")
      provisional.should be_a(Facet::IAM::MFA::SetupResult)
      secret = provisional.as(Facet::IAM::MFA::SetupResult).secret
      code = Facet::IAM::TOTP.generate(secret)

      verify = mfa_security_post("/Api/iam/mfa/totp/verify", headers,
        {"code" => code, "password" => "pw-pw-pw"})
      assert_http_status(verify, 403)
      mfa_enabled?(db, account_id).should be_false
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(0)

      Facet::IAM::MFA.verify(db, account_id, code).should be_a(Facet::IAM::MFA::VerifyResult)

      disable = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => account_id, "password" => "pw-pw-pw"})
      assert_http_status(disable, 403)
      mfa_enabled?(db, account_id).should be_true
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)
    end
  end

  it "refuses app-owned API keys on MFA setup and verify" do
    with_db do |db|
      app_id, _ = create_test_app(db, "mfa-app-key",
        client_type: "confidential",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, email: "mfa-app-key@example.com", password: "pw-pw-pw")
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "mfa-app-key",
        nil, app_id)
      headers = bearer_headers(key.key)

      setup = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "pw-pw-pw"})
      assert_http_status(setup, 403)

      provisional = Facet::IAM::MFA.setup(db, account_id, "mfa-app-key@example.com")
      provisional.should be_a(Facet::IAM::MFA::SetupResult)
      code = Facet::IAM::TOTP.generate(provisional.as(Facet::IAM::MFA::SetupResult).secret)

      verify = mfa_security_post("/Api/iam/mfa/totp/verify", headers,
        {"code" => code, "password" => "pw-pw-pw"})
      assert_http_status(verify, 403)
      mfa_enabled?(db, account_id).should be_false
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(0)
    end
  end

  it "requires a recent password or MFA confirmation on setup, verify, and disable" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-confirm@example.com", password: "pw-pw-pw")
      headers = bearer_headers(mfa_security_session_token(account_id))

      missing = mfa_security_post("/Api/iam/mfa/totp/setup", headers,
        {"account" => "mfa-confirm@example.com"})
      assert_http_status(missing, 403)
      JSON.parse(missing.body)["error"].as_s.should contain("Recent password or MFA confirmation")

      wrong = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "wrong-password"})
      assert_http_status(wrong, 403)
      JSON.parse(wrong.body)["error"].as_s.should eq("Recent confirmation is invalid")

      setup = mfa_security_post("/Api/iam/mfa/totp/setup", headers,
        {"account" => "mfa-confirm@example.com", "password" => "pw-pw-pw"})
      assert_http_status(setup, 200)
      secret = JSON.parse(setup.body)["secret"].as_s
      code = Facet::IAM::TOTP.generate(secret)

      no_confirm = mfa_security_post("/Api/iam/mfa/totp/verify", headers, {"code" => code})
      assert_http_status(no_confirm, 403)
      mfa_enabled?(db, account_id).should be_false
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(0)

      wrong_confirm = mfa_security_post("/Api/iam/mfa/totp/verify", headers,
        {"code" => code, "password" => "wrong-password"})
      assert_http_status(wrong_confirm, 403)
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(0)

      verify = mfa_security_post("/Api/iam/mfa/totp/verify", headers,
        {"code" => code, "password" => "pw-pw-pw"})
      assert_http_status(verify, 200)
      JSON.parse(verify.body)["backup_codes"].as_a.size.should eq(Facet::IAM::BackupCodes::COUNT)

      no_confirm_disable = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => account_id})
      assert_http_status(no_confirm_disable, 403)
      mfa_enabled?(db, account_id).should be_true

      wrong_disable = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => account_id, "password" => "wrong-password"})
      assert_http_status(wrong_disable, 403)
      mfa_enabled?(db, account_id).should be_true

      disabled = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => account_id, "password" => "pw-pw-pw"})
      assert_http_status(disabled, 200)
      mfa_enabled?(db, account_id).should be_false
    end
  end

  it "accepts a current MFA code as confirmation and keeps the current enrollment active until verification" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-rotate@example.com", password: "pw-pw-pw", mfa_enabled: true)
      doc_ref = "iam.Account.#{account_id}"
      old_secret = Facet::IAM::TOTP.generate_secret
      Facet::Secrets.set(db, doc_ref, "mfa", old_secret,
        mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
      Facet::IAM::AuthState.try_advance_totp_step(db, doc_ref, 0_i64)
      old_codes = Facet::IAM::BackupCodes.generate(db, account_id).codes

      headers = bearer_headers(mfa_security_session_token(account_id))

      setup = mfa_security_post("/Api/iam/mfa/totp/setup", headers,
        {"mfa_code" => Facet::IAM::TOTP.generate(old_secret)})
      assert_http_status(setup, 200)
      new_secret = JSON.parse(setup.body)["secret"].as_s
      new_secret.should_not eq(old_secret)
      Facet::Secrets.reveal(db, doc_ref, "mfa_pending").should eq(new_secret)

      # The active secret, its backup codes, and the enabled flag all stay
      # intact until the replacement verifies.
      Facet::Secrets.reveal(db, doc_ref, "mfa").should eq(old_secret)
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)
      mfa_enabled?(db, account_id).should be_true

      # A wrong pending code must not disturb the active enrollment.
      failed = Facet::IAM::MFA.verify(db, account_id, "000000")
      failed.should be_a(Facet::ServiceError)
      Facet::Secrets.reveal(db, doc_ref, "mfa").should eq(old_secret)
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)
      mfa_enabled?(db, account_id).should be_true

      new_code = Facet::IAM::TOTP.generate(new_secret)
      # The setup confirmation consumed the current TOTP step; use the next
      # step so the confirmation is not a replay.
      verify = mfa_security_post("/Api/iam/mfa/totp/verify", headers,
        {"code" => new_code, "mfa_code" => Facet::IAM::TOTP.generate(old_secret, Time.utc.to_unix + 30)})
      assert_http_status(verify, 200)
      Facet::Secrets.reveal(db, doc_ref, "mfa").should eq(new_secret)
      Facet::Secrets.reveal(db, doc_ref, "mfa_pending").should be_nil
      Facet::IAM::BackupCodes.consume(db, account_id, old_codes.first).should be_false
      Facet::IAM::BackupCodes.remaining(db, account_id).should eq(Facet::IAM::BackupCodes::COUNT)

      replay = Facet::IAM::MFA.verify(db, account_id, new_code)
      expect_service_error(replay, 401)
    end
  end

  it "rejects replaying the same TOTP code for a second recent confirmation" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-confirm-replay@example.com",
        password: "pw-pw-pw", mfa_enabled: true)
      doc_ref = "iam.Account.#{account_id}"
      secret = Facet::IAM::TOTP.generate_secret
      Facet::Secrets.set(db, doc_ref, "mfa", secret,
        mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
      code = Facet::IAM::TOTP.generate(secret)

      Facet::IAM::MFA.confirm_recent(db, account_id, nil, code).should be_nil

      replay = Facet::IAM::MFA.confirm_recent(db, account_id, nil, code)
      err = expect_service_error(replay, 403)
      err.message.should eq("Recent confirmation is invalid")
    end
  end

  it "throttles repeated wrong password confirmations on setup and answers 429" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-confirm-throttle@example.com", password: "pw-pw-pw")
      headers = bearer_headers(mfa_security_session_token(account_id))

      (Facet::IAM::MFA::MFA_CONFIRM_ATTEMPTS - 1).times do
        wrong = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "wrong-password"})
        assert_http_status(wrong, 403)
      end

      # The attempt that reaches the limit answers 429, and every later
      # confirmation is refused before the credential check.
      limit = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "wrong-password"})
      assert_http_status(limit, 429)
      blocked = mfa_security_post("/Api/iam/mfa/totp/setup", headers, {"password" => "pw-pw-pw"})
      assert_http_status(blocked, 429)

      Facet::IAM::LoginThrottle.get_mfa_confirm_attempts(account_id)
        .should eq(Facet::IAM::MFA::MFA_CONFIRM_ATTEMPTS)
    end
  end

  it "shares the confirmation limit between password and MFA code guesses on disable" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-confirm-shared@example.com",
        password: "pw-pw-pw", mfa_enabled: true)
      doc_ref = "iam.Account.#{account_id}"
      secret = Facet::IAM::TOTP.generate_secret
      Facet::Secrets.set(db, doc_ref, "mfa", secret,
        mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
      headers = bearer_headers(mfa_security_session_token(account_id))

      2.times do
        wrong_pw = mfa_security_post("/Api/iam/mfa/disable", headers,
          {"account_id" => account_id, "password" => "wrong-password"})
        assert_http_status(wrong_pw, 403)
      end
      2.times do
        wrong_code = mfa_security_post("/Api/iam/mfa/disable", headers,
          {"account_id" => account_id, "mfa_code" => "000000"})
        assert_http_status(wrong_code, 403)
      end

      limit = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => account_id, "mfa_code" => "000000"})
      assert_http_status(limit, 429)
      mfa_enabled?(db, account_id).should be_true
    end
  end

  it "resets the confirmation counter after a correct confirmation" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-confirm-reset@example.com",
        password: "pw-pw-pw", mfa_enabled: true)
      doc_ref = "iam.Account.#{account_id}"
      secret = Facet::IAM::TOTP.generate_secret
      Facet::Secrets.set(db, doc_ref, "mfa", secret,
        mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
      headers = bearer_headers(mfa_security_session_token(account_id))

      2.times do
        wrong = mfa_security_post("/Api/iam/mfa/totp/setup", headers,
          {"password" => "wrong-password"})
        assert_http_status(wrong, 403)
      end
      Facet::IAM::LoginThrottle.get_mfa_confirm_attempts(account_id).should eq(2)

      confirmed = mfa_security_post("/Api/iam/mfa/totp/setup", headers,
        {"mfa_code" => Facet::IAM::TOTP.generate(secret)})
      assert_http_status(confirmed, 200)
      Facet::IAM::LoginThrottle.get_mfa_confirm_attempts(account_id).should eq(0)
    end
  end

  it "accepts a freshly minted session as the recent confirmation on setup and verify" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-fresh@example.com", password: "pw-pw-pw")
      headers = bearer_headers(mfa_security_session_token(account_id, fresh: true))

      # No confirmation — the fresh session authorizes the enrollment.
      setup = mfa_security_post("/Api/iam/mfa/totp/setup", headers,
        {"account" => "mfa-fresh@example.com"})
      assert_http_status(setup, 200)
      secret = JSON.parse(setup.body)["secret"].as_s
      code = Facet::IAM::TOTP.generate(secret)

      verify = mfa_security_post("/Api/iam/mfa/totp/verify", headers, {"code" => code})
      assert_http_status(verify, 200)
      mfa_enabled?(db, account_id).should be_true
      JSON.parse(verify.body)["backup_codes"].as_a.size.should eq(Facet::IAM::BackupCodes::COUNT)
    end
  end

  it "still requires a confirmation to disable MFA from a fresh session" do
    with_db do |db|
      account_id = create_test_account(db, email: "mfa-fresh-disable@example.com",
        password: "pw-pw-pw", mfa_enabled: true)
      doc_ref = "iam.Account.#{account_id}"
      secret = Facet::IAM::TOTP.generate_secret
      Facet::Secrets.set(db, doc_ref, "mfa", secret,
        mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})
      headers = bearer_headers(mfa_security_session_token(account_id, fresh: true))

      disable = mfa_security_post("/Api/iam/mfa/disable", headers, {"account_id" => account_id})
      assert_http_status(disable, 403)
      mfa_enabled?(db, account_id).should be_true
    end
  end

  it "refuses disabling MFA on an account above the caller's role ceiling" do
    with_db do |db|
      # A lower-level operator role that holds `mfa_disable`.
      create_test_role(db, "mfa_operator", [
        oauth_perm("read", "*.*"),
        oauth_perm("mfa_disable", "iam.Account"),
      ], 30)

      # A higher-level target (admin, level 100) with a live enrollment.
      target_id = create_test_account(db, email: "mfa-ceiling-target@example.com",
        password: "pw-pw-pw", mfa_enabled: true,
        roles: ["iam.Roles.admin"], default_role: "iam.Roles.admin")
      doc_ref = "iam.Account.#{target_id}"
      secret = Facet::IAM::TOTP.generate_secret
      Facet::Secrets.set(db, doc_ref, "mfa", secret,
        mode: "sealed", set_by: "system", meta: {"mfa_type" => "totp"})

      operator_id = create_test_account(db, email: "mfa-ceiling-operator@example.com",
        password: "pw-pw-pw",
        roles: ["iam.Roles.mfa_operator"], default_role: "iam.Roles.mfa_operator")
      headers = bearer_headers(mfa_security_session_token(operator_id, "iam.Roles.mfa_operator"))

      disable = mfa_security_post("/Api/iam/mfa/disable", headers,
        {"account_id" => target_id, "password" => "pw-pw-pw"})
      assert_http_status(disable, 403)
      mfa_enabled?(db, target_id).should be_true
    end
  end
end
