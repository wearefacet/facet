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
describe "IAM credential revocation on password write", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    begin
      example.run
    ensure
      redis_cleanup
    end
  end

  it "keeps the durable API-key revocation when Redis session deletion fails" do
    with_db do |db|
      account_id = create_test_account(db, email: "reset-redis-down@example.com", password: "old-password-1")
      sid, rid = Facet::IAM::RedisSession.create(account_id: account_id, active_role: "iam.Roles.admin")
      with_redis do |r|
        r.hset("session:#{sid}", "created_at", (Time.utc - 60.seconds).to_rfc3339)
      end
      key = Facet::IAM::ApiKey.generate(db, account_id, "iam.Roles.admin", "ci")
      token = mint_reset_token(db, account_id)

      original = Facet::Config.instance
      proxy = RedisProxy.new(original.event.url)
      proxied_url = proxy.start
      Facet::Config.instance = Facet::Config.new(
        snapshot_every: original.snapshot_every,
        iam: original.iam,
        event: Facet::Event::Config.new(
          url: proxied_url,
          partitions: original.event.partitions,
          maxlen: original.event.maxlen,
          stream: original.event.stream,
        ),
        host: original.host,
        base_url: original.base_url,
        artifact_base_url: original.artifact_base_url,
        artifact_grant_secret: original.artifact_grant_secret,
        artifact_grant_secret_previous: original.artifact_grant_secret_previous,
        artifact: original.artifact,
        domains: original.domains,
        mail: original.mail,
        assistant: original.assistant,
        lua: original.lua,
        hooks: original.hooks,
        mcp: original.mcp,
        sidecar: original.sidecar,
        tombstone: original.tombstone,
        mutations: original.mutations,
        cache: original.cache,
        websocket: original.websocket,
        jobs: original.jobs,
        webhook: original.webhook,
        secrets: original.secrets,
        import_export: original.import_export,
        memory: original.memory,
        dev: original.dev,
        database: original.database,
        logs: original.logs,
        localization: original.localization,
        write_limiter: original.write_limiter,
        notifications: original.notifications,
        packages: original.packages,
        app_hosting: original.app_hosting,
        trusted_proxies: original.trusted_proxies,
      )
      begin
        proxy.pause
        result = Facet::IAM::PasswordReset.confirm(db, token, "new-password-1")
        result.should be_a(Facet::IAM::PasswordReset::Confirmed)
      ensure
        proxy.resume
        proxy.close
        Facet::Config.instance = original
      end

      Facet::IAM::ApiKey.verify(db, key.key).should be_nil
      Facet::IAM::RedisSession.load(sid).should_not be_nil

      # The durably recorded password change still refuses the old refresh
      # token once Redis is reachable again, and deletes the stale session.
      refresh = Facet::IAM::Refresh.call(db, "#{sid}.#{rid}")
      refresh.should be_a(Facet::ServiceError)
      refresh.as(Facet::ServiceError).status.should eq(401)
      Facet::IAM::RedisSession.load(sid).should be_nil
    end
  end

  it "revokes a session minted under an old password version without Redis deletion" do
    with_db do |db|
      account_id = create_test_account(db, email: "version-revoke@example.com", password: "old-password-1")
      login = Facet::IAM::Login.call(db, email: "version-revoke@example.com",
        password: "old-password-1", cookie: false).as(Facet::IAM::Login::TokensEmitted).result
      Facet::IAM::RedisSession.load(login.session_id).not_nil!.password_version.should_not be_nil

      # Simulate a password write whose best-effort Redis deletion did not run.
      Facet::Secrets.set(db, "iam.Account.#{account_id}", "password", "new-password-1",
        mode: "hash", set_by: account_id)

      result = Facet::IAM::Refresh.call(db, login.refresh_token, cookie: false)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(401)
      Facet::IAM::RedisSession.load(login.session_id).should be_nil
    end
  end

  it "captures the password version with the verified credential" do
    with_db do |db|
      account_id = create_test_account(db, email: "verify-version@example.com", password: "old-password-1")
      ref = "iam.Account.#{account_id}"
      version = Facet::Secrets.version(db, ref, "password").not_nil!
      Facet::Secrets.verify_version(db, ref, "password", "old-password-1").should eq(version)
      Facet::Secrets.verify_version(db, ref, "password", "wrong-password").should be_nil
    end
  end

  it "refuses session issuance when the verified password version is stale" do
    with_db do |db|
      account_id = create_test_account(db, email: "stale-version@example.com", password: "old-password-1")
      old_version = Facet::IAM::CredentialRevocation.password_version(db, account_id).not_nil!
      Facet::Secrets.set(db, "iam.Account.#{account_id}", "password", "new-password-1",
        mode: "hash", set_by: account_id)

      result = Facet::IAM::SessionEmit.call(db, account_id, "iam.Roles.admin", false,
        password_version: old_version)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(401)
      Facet::IAM::RedisSession.list_account_sessions(account_id).should be_empty
    end
  end

  it "clears a pending MFA challenge on password reset and refuses its stale version" do
    with_db do |db|
      ctx = create_mfa_account(db)
      account_id = ctx[:account_id]
      old_version = Facet::IAM::CredentialRevocation.password_version(db, account_id).not_nil!
      login = Facet::IAM::Login.call(db, email: "test@example.com", password: "test-password", cookie: false)
      login.should be_a(Facet::IAM::Login::MFARequired)
      challenge_id = login.as(Facet::IAM::Login::MFARequired).challenge_id
      code = Facet::IAM::TOTP.generate(ctx[:secret])

      token = mint_reset_token(db, account_id)
      Facet::IAM::PasswordReset.confirm(db, token, "new-password-1")
        .should be_a(Facet::IAM::PasswordReset::Confirmed)

      Facet::Redis.with_client do |r|
        r.hgetall("challenge:#{challenge_id}").as?(Array).try(&.empty?).should be_true
        r.get("challenge_active:#{account_id}").should be_nil

        # Simulate a challenge that survived a Redis deletion failure: its
        # stored version is stale and the code is refused.
        r.hset("challenge:#{challenge_id}",
          "account_id", account_id, "active_role", "iam.Roles.admin", "type", "totp",
          "cookie_requested", "false", "attempts_remaining", "5",
          "password_version", old_version.to_s)
        r.expire("challenge:#{challenge_id}", 300)
        result = Facet::IAM::Challenge.call(db, challenge_id, code)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(401)
      end
    end
  end

  it "clears a pending enroll token on password reset and refuses its stale version" do
    with_mfa_enforcement("always") do
      with_db do |db|
        account_id = create_test_account(db, email: "enroll-revoke@example.com",
          password: "old-password-1", mfa_enabled: false)
        old_version = Facet::IAM::CredentialRevocation.password_version(db, account_id).not_nil!
        login = Facet::IAM::Login.call(db, email: "enroll-revoke@example.com",
          password: "old-password-1", cookie: false)
        login.should be_a(Facet::IAM::Login::EnrollmentRequired)
        enroll = login.as(Facet::IAM::Login::EnrollmentRequired)
        code = Facet::IAM::TOTP.generate(enroll.secret)

        token = mint_reset_token(db, account_id)
        Facet::IAM::PasswordReset.confirm(db, token, "new-password-1")
          .should be_a(Facet::IAM::PasswordReset::Confirmed)

        Facet::IAM::EnrollToken.load_enroll_token(enroll.enroll_token).should be_nil

        # Simulate a token that survived a Redis deletion failure.
        Facet::Redis.with_client do |r|
          r.hset("enroll:#{enroll.enroll_token}",
            "account_id", account_id, "active_role", "iam.Roles.admin",
            "cookie_requested", "false", "attempts_remaining", "5",
            "password_version", old_version.to_s)
          r.expire("enroll:#{enroll.enroll_token}", 300)
          result = Facet::IAM::Enroll.verify(db, enroll.enroll_token, code)
          result.should be_a(Facet::ServiceError)
          result.as(Facet::ServiceError).status.should eq(401)
          r.exists("enroll:#{enroll.enroll_token}").should eq(0)
        end
      end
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
