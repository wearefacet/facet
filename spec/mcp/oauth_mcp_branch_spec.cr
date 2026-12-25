# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../../src/oauth/authorize"
require "../../src/oauth/token"
require "../../src/oauth/code_store"
require "../../src/oauth/refresh"
require "../../src/mcp/dispatch"
require "../../src/mcp"
require "../support/oauth_helper"

# MCP branch of the OAuth flow (`doc/backend/mcp.md`).
#
# End-to-end, service-level: authorize (resource + role) → code → token
# (`aud` minted, no `app` claim) → refresh (account-active + role-held only).
#
# Acceptance:
# - `build_mcp_consent` lists held roles without app machinery; rejects a
#   pinned role the user does not hold (no silent fallback).
# - `issue_mcp_code` records resource + role into the code.
# - Token mints an access token with `aud` = resource and **no** `app`
#   claim; the session is browser-session-shaped.
# - User losing the role between authorize and token → `invalid_grant`.
# - Refresh revalidates account-active + role-held; suspended account or revoked
#   role kills the session.
def mcp_params(client_id : String, redirect_uri = "http://localhost:4004/callback") : Facet::OAuth::Authorize::Params
  Facet::OAuth::Authorize.parse_params(
    client_id: client_id,
    redirect_uri: redirect_uri,
    state: nil,
    code_challenge: s256_challenge("mcp_verifier"),
    code_challenge_method: "S256",
    scope: nil,
    resource: Facet::MCP.resource_identifier("iam.Roles.editor"),
  )
end

describe "OAuth MCP branch", tags: ["db", "redis"] do
  before_each { redis_cleanup }
  after_each { redis_cleanup }
  before_each_seed_iam

  it "runs authorize → token end to end and mints aud with no app claim" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      params = mcp_params(client_id)
      screen = Facet::OAuth::Authorize.build_mcp_consent(db, account_id, params, nil, "http://localhost:4004")
      screen.resource.should eq(Facet::MCP.resource_identifier("iam.Roles.editor"))
      screen.roles.map(&.role_id).should contain("iam.Roles.editor")

      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued_code.app_id.should eq("")

      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      decoded = Facet::IAM::JWT.decode(issued.access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["typ"].as_s.should eq("access")
      decoded.payload["aud"].as_s.should eq(Facet::MCP.resource_identifier("iam.Roles.editor"))
      decoded.payload["role"].as_s.should eq("iam.Roles.editor")
      decoded.payload["app"]?.should be_nil

      # The session carries the explicit MCP kind, audience, client binding,
      # and pinned role; its `app` field stays empty.
      sid = decoded.payload["sid"].as_s
      session = Facet::IAM::RedisSession.load(sid)
      session.should_not be_nil
      session.not_nil!.app.should be_empty
      session.not_nil!.kind.should eq(Facet::IAM::RedisSession::KIND_MCP)
      session.not_nil!.audience.should eq(Facet::MCP.resource_identifier("iam.Roles.editor"))
      session.not_nil!.client_id.should eq(client_id)
      session.not_nil!.role_pinned.should be_true
    end
  end

  it "stores ip and user_agent on the MCP session and updates them on refresh" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
        ip: "203.0.113.72",
        user_agent: "MCP-Client/1.0",
      )

      decoded = Facet::IAM::JWT.decode(issued.access_token, Facet::IAM::TokenEmitter.keys)
      sid = decoded.payload["sid"].as_s
      session = Facet::IAM::RedisSession.load(sid)
      session.should_not be_nil
      session.try(&.user_agent).should eq("MCP-Client/1.0")
      session.try(&.ip).should eq("203.0.113.72")

      backdate_refresh_issued_at(issued.refresh_token)
      Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id,
        ip: "198.51.100.72", user_agent: "MCP-Client/2.0")

      updated = Facet::IAM::RedisSession.load(sid)
      updated.should_not be_nil
      updated.try(&.user_agent).should eq("MCP-Client/2.0")
      updated.try(&.ip).should eq("198.51.100.72")
    end
  end

  it "rejects consent for a pinned role the account does not hold" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      create_test_role(db, "viewer", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.viewer"], default_role: "iam.Roles.viewer")
      client_id = create_test_mcp_client(db)

      ex = expect_raises(Facet::OAuth::Authorize::InvalidRequest, /does not hold/) do
        Facet::OAuth::Authorize.build_mcp_consent(db, account_id, mcp_params(client_id), "iam.Roles.editor", "http://localhost:4004")
      end
      # The role document exists — the answer stays the consent denial (B-157).
      ex.error_code.should eq("access_denied")
      ex.status.should eq(403)
    end
  end

  it "answers invalid_request (400) for a pinned role that does not exist (B-157)" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      # `iam.Roles.ghost` names no role document — a malformed request, not
      # a consent denial.
      ex = expect_raises(Facet::OAuth::Authorize::InvalidRequest, /Unknown role/) do
        Facet::OAuth::Authorize.build_mcp_consent(db, account_id, mcp_params(client_id), "iam.Roles.ghost", "http://localhost:4004")
      end
      ex.error_code.should eq("invalid_request")
      ex.status.should eq(400)
    end
  end

  it "answers access_denied for a pinned role whose connectivity excludes mcp" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      # The role exists and is held, but its connectivity list excludes the
      # `mcp` channel — the pinned screen denies with the same shape as an
      # unheld role, never a malformed request.
      db.exec("UPDATE projections SET content = jsonb_set(content, '{connectivity}', '[]'::jsonb) " \
              "WHERE domain = 'iam' AND doc_type = 'Roles' AND id = 'iam.Roles.editor' AND deleted_at IS NULL")

      ex = expect_raises(Facet::OAuth::Authorize::InvalidRequest, /not usable/) do
        Facet::OAuth::Authorize.build_mcp_consent(db, account_id, mcp_params(client_id), "iam.Roles.editor", "http://localhost:4004")
      end
      ex.error_code.should eq("access_denied")
      ex.status.should eq(403)
    end
  end

  it "rejects issue_mcp_code when the elected role is not held" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      expect_raises(Facet::OAuth::Authorize::AccessDenied) do
        Facet::OAuth::Authorize.issue_mcp_code(db, account_id, mcp_params(client_id), "iam.Roles.admin")
      end
    end
  end

  it "rejects issue_mcp_code when the elected role's connectivity excludes mcp" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      # A held, live role that lost the `mcp` channel cannot elect into an
      # MCP code — a redirect-eligible consent denial.
      db.exec("UPDATE projections SET content = jsonb_set(content, '{connectivity}', '[]'::jsonb) " \
              "WHERE domain = 'iam' AND doc_type = 'Roles' AND id = 'iam.Roles.editor' AND deleted_at IS NULL")

      expect_raises(Facet::OAuth::Authorize::AccessDenied) do
        Facet::OAuth::Authorize.issue_mcp_code(db, account_id, mcp_params(client_id), "iam.Roles.editor")
      end
    end
  end

  it "rejects issue_mcp_code without a resource parameter" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      params = Facet::OAuth::Authorize.parse_params(
        client_id: client_id, redirect_uri: "http://localhost:4004/callback",
        state: nil, code_challenge: "c", code_challenge_method: "S256", scope: nil,
        resource: nil,
      )
      expect_raises(Facet::OAuth::Authorize::InvalidRequest, /Missing 'resource'/) do
        Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      end
    end
  end

  it "rejects token redemption when the account lost the role between authorize and token" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")

      # Strip the role from the account projection.
      db.exec("UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) WHERE id = $1", account_id)

      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(
          db,
          grant_type: "authorization_code",
          code: issued_code.code,
          redirect_uri: params.redirect_uri,
          code_verifier: "mcp_verifier",
          client_id: client_id,
        )
      end
      ex.error_code.should eq("invalid_grant")
    end
  end

  it "rejects token redemption when the account is disabled between authorize and token" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")

      db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
        account_id, "disabled")

      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(
          db,
          grant_type: "authorization_code",
          code: issued_code.code,
          redirect_uri: params.redirect_uri,
          code_verifier: "mcp_verifier",
          client_id: client_id,
        )
      end
      ex.error_code.should eq("invalid_grant")
      ex.message.to_s.should contain("Account is not active")
    end
  end

  it "rejects token redemption when the account status is missing (fail closed)" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")

      db.exec("UPDATE projections SET content = content - 'status' " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1", account_id)

      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(
          db,
          grant_type: "authorization_code",
          code: issued_code.code,
          redirect_uri: params.redirect_uri,
          code_verifier: "mcp_verifier",
          client_id: client_id,
        )
      end
      ex.error_code.should eq("invalid_grant")
      ex.message.to_s.should contain("Account is not active")
    end
  end

  it "rejects token redemption when the role connectivity excludes mcp" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")

      db.exec("UPDATE projections SET content = jsonb_set(content, '{connectivity}', '[]'::jsonb) " \
              "WHERE domain = 'iam' AND doc_type = 'Roles' AND id = 'iam.Roles.editor' AND deleted_at IS NULL")

      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(
          db,
          grant_type: "authorization_code",
          code: issued_code.code,
          redirect_uri: params.redirect_uri,
          code_verifier: "mcp_verifier",
          client_id: client_id,
        )
      end
      ex.error_code.should eq("invalid_grant")
      ex.message.to_s.should contain("connectivity excludes")
    end
  end

  it "refreshes an MCP session with account-active + role-held revalidation only" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      backdate_refresh_issued_at(issued.refresh_token)
      refreshed = Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id)

      decoded = Facet::IAM::JWT.decode(refreshed.access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["aud"].as_s.should eq(Facet::MCP.resource_identifier("iam.Roles.editor"))
      decoded.payload["app"]?.should be_nil
      # Rotation produced a fresh refresh token.
      refreshed.refresh_token.should_not eq(issued.refresh_token)
    end
  end

  it "binds MCP issuance and refresh tokens to the DPoP key (cnf.jkt)" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")

      htu = "https://localhost:3000/OAuth/token"
      pair = dpop_key_pair
      proof = sign_dpop_proof(pair, htm: "POST", htu: htu)
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
        dpop_proof: proof,
        htu: htu,
      )
      issued.token_type.should eq("DPoP")
      decoded = Facet::IAM::JWT.decode(issued.access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["cnf"].as_h["jkt"].as_s.should eq(pair.jkt)

      backdate_refresh_issued_at(issued.refresh_token)
      refresh_proof = sign_dpop_proof(pair, htm: "POST", htu: htu)
      refreshed = Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token,
        client_id: client_id, dpop_proof: refresh_proof, htu: htu)
      refreshed.token_type.should eq("DPoP")
      refreshed_decoded = Facet::IAM::JWT.decode(refreshed.access_token, Facet::IAM::TokenEmitter.keys)
      refreshed_decoded.payload["cnf"].as_h["jkt"].as_s.should eq(pair.jkt)
    end
  end

  it "rejects a browser refresh token on the MCP path and keeps the session" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      session_id, refresh_id = Facet::IAM::RedisSession.create(
        account_id: account_id, active_role: "iam.Roles.editor",
      )

      ex = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, "#{session_id}.#{refresh_id}", client_id: "cid_any")
      end
      ex.error_code.should eq("invalid_grant")
      ex.message.to_s.should contain("not an MCP session")

      # Kind mismatch is not theft: the browser session survives for IAM refresh.
      Facet::IAM::RedisSession.load(session_id).should_not be_nil
    end
  end

  it "binds MCP refresh to the issuing client_id" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      backdate_refresh_issued_at(issued.refresh_token)
      missing = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token)
      end
      missing.error_code.should eq("invalid_grant")
      missing.message.to_s.should contain("Missing 'client_id'")

      wrong = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: "cid_other")
      end
      wrong.error_code.should eq("invalid_grant")
      wrong.message.to_s.should contain("not bound to this client")

      # The wrong-client attempts ran before reuse detection; the bound client
      # still refreshes the session.
      backdate_refresh_issued_at(issued.refresh_token)
      refreshed = Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id)
      refreshed.access_token.should_not be_empty
      refreshed.refresh_token.should_not eq(issued.refresh_token)
      refreshed_aud = Facet::IAM::JWT.decode(refreshed.access_token, Facet::IAM::TokenEmitter.keys).payload["aud"].as_s
      refreshed_aud.should eq(Facet::MCP.resource_identifier("iam.Roles.editor"))
    end
  end

  it "kills the MCP session on refresh when the account is suspended" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', '\"suspended\"') WHERE id = $1", account_id)

      backdate_refresh_issued_at(issued.refresh_token)
      ex = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")

      # The session is gone — reuse of the same refresh token cannot revive it.
      sid = issued.refresh_token.split('.', 2)[0]
      Facet::IAM::RedisSession.load(sid).should be_nil
    end
  end

  it "kills the MCP session on refresh when the role was revoked" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      db.exec("UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) WHERE id = $1", account_id)

      backdate_refresh_issued_at(issued.refresh_token)
      ex = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")
    end
  end

  it "kills the MCP session on refresh when the role's connectivity drops the mcp channel" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      # Flip the role down to browser-only. Refresh is the sole enforcement
      # point — the still-live access token stays valid until its TTL.
      db.exec("UPDATE projections SET content = jsonb_set(content, '{connectivity}', '[]'::jsonb) " \
              "WHERE domain = 'iam' AND doc_type = 'Roles' AND id = 'iam.Roles.editor' AND deleted_at IS NULL")

      backdate_refresh_issued_at(issued.refresh_token)
      ex = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")

      # The session is gone — reuse of the same refresh token cannot revive it.
      sid = issued.refresh_token.split('.', 2)[0]
      Facet::IAM::RedisSession.load(sid).should be_nil
    end
  end

  it "applies the refresh floor on the MCP path" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )

      # No backdate — the token was issued just now, inside the floor.
      ex = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, issued.refresh_token, client_id: client_id)
      end
      ex.error_code.should eq("slow_down")
      ex.status.should eq(429)
    end
  end

  it "rejects stale refresh tokens on the MCP path (reuse detection)" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)
      params = mcp_params(client_id)
      issued_code = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")
      issued = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: params.redirect_uri,
        code_verifier: "mcp_verifier",
        client_id: client_id,
      )
      old_refresh = issued.refresh_token

      # Rotate once — the presented token becomes prev_refresh_id but the
      # grace window has not started ticking in our favor for a *third*
      # presentation. Presenting a fabricated value must fail as stale.
      # Backdate the floor — the rotate below re-stamped it.
      backdate_refresh_issued_at(old_refresh)
      Facet::OAuth::Refresh.call_mcp(db, old_refresh, client_id: client_id)
      forged = "#{old_refresh.split('.', 2)[0]}.#{Random::Secure.hex(32)}"
      backdate_refresh_issued_at(forged)
      ex = expect_raises(Facet::OAuth::Refresh::Error) do
        Facet::OAuth::Refresh.call_mcp(db, forged, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")
    end
  end

  it "requires the MCP redirect_uri to match the client's registered list" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db,
        ["http://localhost:4004/callback", "http://localhost:4004/alternate"])

      exact = mcp_params(client_id, "http://localhost:4004/alternate")
      screen = Facet::OAuth::Authorize.build_mcp_consent(db, account_id, exact, nil, "http://localhost:4004")
      screen.roles.map(&.role_id).should contain("iam.Roles.editor")

      mismatch = mcp_params(client_id, "http://localhost:4004/not-registered")
      ex = expect_raises(Facet::OAuth::Authorize::InvalidRequest, /does not match any registered URI/) do
        Facet::OAuth::Authorize.build_mcp_consent(db, account_id, mismatch, nil, "http://localhost:4004")
      end
      ex.error_code.should eq("invalid_request")
      ex.status.should eq(400)

      ex2 = expect_raises(Facet::OAuth::Authorize::InvalidRequest, /does not match any registered URI/) do
        Facet::OAuth::Authorize.issue_mcp_code(db, account_id, mismatch, "iam.Roles.editor")
      end
      ex2.error_code.should eq("invalid_request")
      ex2.status.should eq(400)
    end
  end

  it "rejects MCP authorize for an unregistered client_id" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")

      ex = expect_raises(Facet::OAuth::Authorize::InvalidRequest, /No registered OAuth client/) do
        Facet::OAuth::Authorize.build_mcp_consent(db, account_id, mcp_params("unregistered-client"), nil, "http://localhost:4004")
      end
      ex.error_code.should eq("invalid_client")
      ex.status.should eq(400)
    end
  end
end
