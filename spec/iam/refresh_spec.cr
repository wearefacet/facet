# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# A body-mode session: login delivered the tokens in the JSON body
# (`cookie: false`). Mirrors `create_session_and_refresh_token`, which
# cannot carry the delivery flag (sessions it creates read as cookie mode).
private def create_body_mode_session(db)
  account_id = create_test_account(db)
  session_id, refresh_id = Facet::IAM::RedisSession.create(
    account_id: account_id,
    active_role: "iam.Roles.admin",
    cookie_delivery: false,
  )
  {account_id: account_id, session_id: session_id, refresh_token: "#{session_id}.#{refresh_id}"}
end

# Resets Redis and the database between inlined scenarios of one merged example.
private def reset_refresh_spec : Nil
  redis_cleanup
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

describe Facet::IAM::Refresh, tags: ["db", "redis"] do
  before_each do
    redis_cleanup
  end

  after_each do
    redis_cleanup
  end

  it "refreshes and rotates tokens, enforces role/session rules and rejects invalid or non-browser sessions" do
    # refreshes and rotates tokens with valid refresh token without a refresh LoginEvent
    with_db do |db|
      # refreshes tokens with valid refresh token
      ctx = create_session_and_refresh_token(db)
      result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
      result.should be_a(Facet::IAM::Refresh::TokensEmitted)
      token_result = result.as(Facet::IAM::Refresh::TokensEmitted).result
      token_result.account_id.should eq(ctx[:account_id])
      token_result.active_role.should eq("iam.Roles.admin")
      token_result.access_token.should_not be_empty
      token_result.refresh_token.should_not be_empty
      token_result.cookie.should be_true

      # rotates the refresh token
      # The new refresh token should be different
      new_refresh = token_result.refresh_token
      new_refresh.should_not eq(ctx[:refresh_token])
      # The old refresh token should still work during the grace window
      result2 = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
      result2.should be_a(Facet::IAM::Refresh::TokensEmitted)

      # writes no refresh LoginEvent (the backend log carries the trace)
      events = db.query_all(
        "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' AND deleted_at IS NULL",
        as: JSON::Any
      )
      events.any? { |e| e["event"]?.try(&.as_s) == "refresh" }.should be_false
    end

    # updates user_agent and ip metadata on rotation
    reset_refresh_spec
    with_db do |db|
      account_id = create_test_account(db)
      session_id, refresh_id = Facet::IAM::RedisSession.create(
        account_id: account_id,
        active_role: "iam.Roles.admin",
        user_agent: "OldAgent/1.0",
        ip: "10.0.0.1",
      )

      result = Facet::IAM::Refresh.call(
        db,
        "#{session_id}.#{refresh_id}",
        user_agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15",
        ip: "203.0.113.50",
      )
      result.should be_a(Facet::IAM::Refresh::TokensEmitted)

      session = Facet::IAM::RedisSession.load(session_id)
      session.should_not be_nil
      session.try(&.user_agent).should eq("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15")
      session.try(&.ip).should eq("203.0.113.50")
    end

    # changes active role when requested
    reset_refresh_spec
    with_db do |db|
      ctx = create_session_and_refresh_token(db, roles: ["iam.Roles.admin", "iam.Roles.editor"], active_role: "iam.Roles.admin")

      result = Facet::IAM::Refresh.call(db, ctx[:refresh_token], role: "iam.Roles.editor")
      result.should be_a(Facet::IAM::Refresh::TokensEmitted)
      token_result = result.as(Facet::IAM::Refresh::TokensEmitted).result
      token_result.active_role.should eq("iam.Roles.editor")
    end

    # refreshes a roleless account's session under the anonymous role (B-120)
    reset_refresh_spec
    with_db do |db|
      # The anonymous role is a production seed; the lighter `seed_test_roles`
      # does not create it, so seed the full role set first.
      ensure_seed_roles_with_dependencies(db)
      ctx = create_session_and_refresh_token(db, roles: [] of String,
        active_role: Facet::IAM::ANONYMOUS_ROLE_ID)

      result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
      result.should be_a(Facet::IAM::Refresh::TokensEmitted)
      token_result = result.as(Facet::IAM::Refresh::TokensEmitted).result
      token_result.active_role.should eq(Facet::IAM::ANONYMOUS_ROLE_ID)
      token_result.available_roles.should be_empty
    end

    # rejects invalid and expired refresh tokens
    reset_refresh_spec
    with_db do |db|
      # rejects refresh with invalid token format
      result = Facet::IAM::Refresh.call(db, "invalid-token")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(401)
      err.message.should eq("Invalid refresh token format")

      # rejects refresh with expired session
      result = Facet::IAM::Refresh.call(db, "nonexistent.unknown")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(401)
      err.message.should eq("Session expired or not found")
    end

    # rejects refresh with unassigned role
    reset_refresh_spec
    with_db do |db|
      ctx = create_session_and_refresh_token(db, roles: ["iam.Roles.admin"], active_role: "iam.Roles.admin")

      result = Facet::IAM::Refresh.call(db, ctx[:refresh_token], role: "iam.Roles.editor")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
      err.message.should eq("Role not assigned")
    end

    # detects refresh token reuse (theft)
    reset_refresh_spec
    with_db do |db|
      ctx = create_session_and_refresh_token(db)

      # First refresh rotates the token
      Facet::IAM::Refresh.call(db, ctx[:refresh_token])

      # Wait for grace window to expire (we can't easily wait, so simulate by
      # rotating again and then presenting a stale token)
      result1 = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
      # After two rotations, the original refresh_id is no longer prev_refresh_id
      # of the current session. The session should be deleted as theft detection.
      result1.should be_a(Facet::IAM::Refresh::TokensEmitted)

      # Now try the original token again — it's stale
      result2 = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
      result2.should be_a(Facet::ServiceError)
      err = result2.as(Facet::ServiceError)
      err.status.should eq(401)
      err.message.should contain("Session revoked")
    end

    # refuses non-browser sessions before rotation or token upgrade
    reset_refresh_spec
    with_db do |db|
      # refuses an app-scoped session — no upgrade to a full user token (S2)
      account_id = create_test_account(db, email: "app-refresh@example.com")
      session_id, refresh_id = Facet::IAM::RedisSession.create_app_session(
        account_id: account_id, active_role: "iam.Roles.admin",
        app: "01FAKEAPP0000000000000", client_id: "cid_fake_app")
      result = Facet::IAM::Refresh.call(db, "#{session_id}.#{refresh_id}")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
      err.message.should contain("App sessions cannot refresh")
      # The session survives — the holder still refreshes it on the OAuth path.
      session = Facet::IAM::RedisSession.load(session_id)
      session.should_not be_nil
      session.not_nil!.refresh_id.should eq(refresh_id)

      # answers the app-session refusal before rotating (theft path untouched)
      redis_cleanup
      account_id = create_test_account(db, email: "app-stale-refresh@example.com")
      session_id, _refresh_id = Facet::IAM::RedisSession.create_app_session(
        account_id: account_id, active_role: "iam.Roles.admin",
        app: "01FAKEAPP0000000000000", client_id: "cid_fake_app")
      # A stale refresh id would normally trip reuse detection and delete the
      # session. The app gate runs first, so the session stays.
      result = Facet::IAM::Refresh.call(db, "#{session_id}.stale-id")
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(403)
      Facet::IAM::RedisSession.load(session_id).should_not be_nil

      # refuses an MCP session — no REST token upgrade even with a role switch
      redis_cleanup
      account_id = create_test_account(db, email: "mcp-refresh@example.com",
        roles: ["iam.Roles.admin", "iam.Roles.editor"], default_role: "iam.Roles.editor")
      session_id, refresh_id = Facet::IAM::RedisSession.create_mcp_session(
        account_id: account_id,
        active_role: "iam.Roles.editor",
        client_id: "cid_mcp_client",
        audience: "https://facet.example/Api/_mcp/iam.Roles.editor",
      )
      result = Facet::IAM::Refresh.call(db, "#{session_id}.#{refresh_id}", role: "iam.Roles.admin")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
      err.message.should contain("MCP sessions cannot refresh")
      # The session survives, its role stays pinned, and the refresh id is
      # untouched — the holder still refreshes it through OAuth.
      session = Facet::IAM::RedisSession.load(session_id).not_nil!
      session.refresh_id.should eq(refresh_id)
      session.active_role.should eq("iam.Roles.editor")

      # refuses a legacy session with no kind conservatively
      redis_cleanup
      ctx = create_session_and_refresh_token(db)
      Facet::Redis.with_client do |redis|
        redis.hdel("session:#{ctx[:session_id]}", "kind")
      end
      result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(403)
      # Refusal happens before reuse detection — the session stays intact.
      Facet::IAM::RedisSession.load(ctx[:session_id]).should_not be_nil
    end

  end
  describe "token delivery mode (B-278)" do
    it "enforces token delivery modes, account status and role revalidation on refresh" do
      # refreshes body-mode sessions and accepts a corrected retry
      with_db do |db|
        # refreshes a body-mode session with cookie: false and returns both tokens
        ctx = create_body_mode_session(db)
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: false)
        result.should be_a(Facet::IAM::Refresh::TokensEmitted)
        emitted = result.as(Facet::IAM::Refresh::TokensEmitted).result
        emitted.cookie.should be_false
        emitted.access_token.should_not be_empty
        emitted.refresh_token.should_not be_empty
        emitted.refresh_token.should_not eq(ctx[:refresh_token])

        # accepts the same refresh token again after a body-mode 422 (trap gone)
        reset_refresh_spec
        ctx = create_body_mode_session(db)
        Facet::IAM::Refresh.call(db, ctx[:refresh_token]).should be_a(Facet::ServiceError)
        corrected = Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: false)
        corrected.should be_a(Facet::IAM::Refresh::TokensEmitted)
      end

      # rejects body-mode delivery mismatches without rotation
      reset_refresh_spec
      with_db do |db|
        # answers 422 to an absent flag on a body-mode session and rotates nothing
        ctx = create_body_mode_session(db)
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should contain("delivery mismatch")
        session = Facet::IAM::RedisSession.load(ctx[:session_id]).not_nil!
        session.refresh_id.should eq(ctx[:refresh_token].split('.', 2)[1])
        session.prev_refresh_id.should be_nil

        # answers 422 to cookie: true on a body-mode session and rotates nothing
        reset_refresh_spec
        ctx = create_body_mode_session(db)
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: true)
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should contain("delivery mismatch")
        session = Facet::IAM::RedisSession.load(ctx[:session_id]).not_nil!
        session.refresh_id.should eq(ctx[:refresh_token].split('.', 2)[1])
        session.prev_refresh_id.should be_nil
      end

      # accepts corrected cookie-mode retries
      reset_refresh_spec
      with_db do |db|
        # answers 422 to cookie: false on a cookie-mode session and rotates nothing
        ctx = create_session_and_refresh_token(db)
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: false)
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should contain("delivery mismatch")
        session = Facet::IAM::RedisSession.load(ctx[:session_id]).not_nil!
        session.refresh_id.should eq(ctx[:refresh_token].split('.', 2)[1])
        session.prev_refresh_id.should be_nil

        # accepts the same refresh token again after a cookie-mode 422
        reset_refresh_spec
        ctx = create_session_and_refresh_token(db)
        Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: false).should be_a(Facet::ServiceError)
        corrected = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        corrected.should be_a(Facet::IAM::Refresh::TokensEmitted)
      end

      # refreshes a cookie-mode session with cookie: true
      reset_refresh_spec
      with_db do |db|
        ctx = create_session_and_refresh_token(db)

        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: true)
        result.should be_a(Facet::IAM::Refresh::TokensEmitted)
        result.as(Facet::IAM::Refresh::TokensEmitted).result.cookie.should be_true
      end

      # rejects refresh and revokes the session when the account is not active
      reset_refresh_spec
      with_db do |db|
        # suspended
        ctx = create_session_and_refresh_token(db)
        db.exec(
          "UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) " \
          "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          ctx[:account_id], "suspended",
        )
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(401)
        err.message.should eq("Account is not active")
        Facet::IAM::RedisSession.load(ctx[:session_id]).should be_nil

        # disabled
        reset_refresh_spec
        ctx = create_session_and_refresh_token(db)
        db.exec(
          "UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) " \
          "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          ctx[:account_id], "disabled",
        )
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(401)
        err.message.should eq("Account is not active")
        Facet::IAM::RedisSession.load(ctx[:session_id]).should be_nil
      end

      # revalidates removed roles and accepts restored access
      reset_refresh_spec
      with_db do |db|
        # rejects refresh when the session's role is no longer assigned
        ctx = create_session_and_refresh_token(db, roles: ["iam.Roles.admin"], active_role: "iam.Roles.admin")
        db.exec(
          "UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) " \
          "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          ctx[:account_id],
        )
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(403)
        err.message.should eq("Role not assigned")

        # rejects refresh after the role is removed but keeps a valid access working
        reset_refresh_spec
        ctx = create_session_and_refresh_token(db)
        db.exec(
          "UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) " \
          "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          ctx[:account_id],
        )
        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(403)

        # Valid access continues: restoring the assignment lets the same
        # session refresh again.
        db.exec(
          "UPDATE projections SET content = jsonb_set(content, '{roles}', jsonb_build_array($2::text)) " \
          "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
          ctx[:account_id], "iam.Roles.admin",
        )
        Facet::IAM::Refresh.call(db, ctx[:refresh_token]).should be_a(Facet::IAM::Refresh::TokensEmitted)
      end

      # answers 401 (reuse) to a stale refresh id even with the wrong delivery mode
      reset_refresh_spec
      with_db do |db|
        ctx = create_body_mode_session(db)

        # Two rotations push the original refresh id past the grace window, so
        # it is stale. Present it with the wrong delivery mode (absent flag):
        # reuse detection runs first, so the answer is the honest 401, not a
        # misleading 422.
        Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: false)
        Facet::IAM::Refresh.call(db, ctx[:refresh_token], cookie: false)

        result = Facet::IAM::Refresh.call(db, ctx[:refresh_token])
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(401)
        err.message.should contain("Session revoked")

        Facet::IAM::RedisSession.load(ctx[:session_id]).should be_nil
      end

    end
  end
end
