# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"
require "../support/redis_helper"

HTTPTest.init

# Credential revocation after a password write: sessions are deleted and API
# keys are soft-revoked so credentials minted under the old password cannot
# keep refreshing or authenticating.
describe "IAM credential revocation on password write" do
  around_each do |example|
    redis_cleanup
    begin
      example.run
    ensure
      redis_cleanup
    end
  end

  it "revokes sessions and API keys on password reset confirm" do
    with_db do |db|
      account_id = create_test_account(db, email: "reset-revoke@example.com", password: "old-password-1")
      sid_a, _ = Facet::IAM::RedisSession.create(account_id: account_id, active_role: "iam.Roles.admin")
      sid_b, _ = Facet::IAM::RedisSession.create(account_id: account_id, active_role: "iam.Roles.admin")
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "ci")
      Facet::IAM::ApiKey.verify(db, key.key).should_not be_nil

      token = mint_reset_token(db, account_id)
      result = Facet::IAM::PasswordReset.confirm(db, token, "new-password-1")
      result.should be_a(Facet::IAM::PasswordReset::Confirmed)

      Facet::IAM::RedisSession.load(sid_a).should be_nil
      Facet::IAM::RedisSession.load(sid_b).should be_nil
      Facet::IAM::RedisSession.list_account_sessions(account_id).should be_empty
      Facet::IAM::ApiKey.verify(db, key.key).should be_nil
      Facet::IAM::ApiKey.list(db, account_id).each(&.revoked_at.should_not(be_nil))

      # Valid access continues with the new password.
      login = Facet::IAM::Login.call(db, email: "reset-revoke@example.com",
        password: "new-password-1", cookie: false)
      login.should be_a(Facet::IAM::Login::TokensEmitted)
    end
  end

  it "revokes sessions and API keys on password change via change_token" do
    with_db do |db|
      account_id = create_test_account(db, email: "change-revoke@example.com", password: "old-password-1")
      sid, _ = Facet::IAM::RedisSession.create(account_id: account_id, active_role: "iam.Roles.admin")
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "ci")
      Facet::IAM::ApiKey.verify(db, key.key).should_not be_nil

      change_token = Facet::IAM::PwdChangeToken.create_pwd_change_token(account_id, 3600)
      body = %({"change_token": #{change_token.to_json}, "old_password": "old-password-1", "new_password": "new-password-1"})
      headers = HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"}
      response = call_api(HTTP::Request.new("POST", "/Api/iam/change-password", headers: headers, body: body))
      assert_http_status(response, 200)

      Facet::IAM::RedisSession.load(sid).should be_nil
      Facet::IAM::RedisSession.list_account_sessions(account_id).should be_empty
      Facet::IAM::ApiKey.verify(db, key.key).should be_nil

      login = Facet::IAM::Login.call(db, email: "change-revoke@example.com",
        password: "new-password-1", cookie: false)
      login.should be_a(Facet::IAM::Login::TokensEmitted)
    end
  end

  it "revokes the current session and API keys on authenticated password change" do
    with_db do |db|
      account_id = create_test_account(db, email: "change-auth-revoke@example.com", password: "old-password-1")
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "ci")
      login = Facet::IAM::Login.call(db, email: "change-auth-revoke@example.com",
        password: "old-password-1", cookie: false).as(Facet::IAM::Login::TokensEmitted).result
      Facet::IAM::RedisSession.load(login.session_id).should_not be_nil

      body = %({"old_password": "old-password-1", "new_password": "new-password-1"})
      headers = HTTP::Headers{
        "X-Requested-With" => "XMLHttpRequest",
        "Authorization"    => "Bearer #{login.access_token}",
      }
      response = call_api(HTTP::Request.new("POST", "/Api/iam/change-password", headers: headers, body: body))
      assert_http_status(response, 200)

      Facet::IAM::RedisSession.load(login.session_id).should be_nil
      Facet::IAM::ApiKey.verify(db, key.key).should be_nil

      # The old credential no longer logs in; the new one does.
      Facet::IAM::Login.call(db, email: "change-auth-revoke@example.com",
        password: "old-password-1", cookie: false).should be_a(Facet::ServiceError)
      Facet::IAM::Login.call(db, email: "change-auth-revoke@example.com",
        password: "new-password-1", cookie: false).should be_a(Facet::IAM::Login::TokensEmitted)
    end
  end

  it "revokes sessions and API keys when an operator issues a temporary password" do
    with_db do |db|
      account_id = create_test_account(db, email: "temp-revoke@example.com", password: "old-password-1")
      sid, _ = Facet::IAM::RedisSession.create(account_id: account_id, active_role: "iam.Roles.admin")
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "ci")

      result = Facet::IAM::Invite.generate_temporary_password(db, account_id)
      result.should be_a(Facet::IAM::Invite::Generated)

      Facet::IAM::RedisSession.load(sid).should be_nil
      Facet::IAM::ApiKey.verify(db, key.key).should be_nil
    end
  end
end
