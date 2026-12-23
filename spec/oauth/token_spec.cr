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
# The MCP branch of `Token.call` dispatches through `authorize.cr` →
# `mcp/protected_resource.cr`, which reads `MCP.base_url` — defined in
# `src/mcp.cr`. The full suite pulls it via the MCP specs; a single-file
# run needs it here.
require "../../src/mcp"
require "../support/oauth_helper"

# OAuth token endpoint.
#
# Service-level tests (no HTTP): exercises `OAuth::Token.call` directly.
# Brief's acceptance:
# - Happy path: code + verifier yields an app JWT (`typ: "app"`).
# - Code replay fails (`invalid_grant`).
# - Wrong verifier fails (`invalid_grant`).
# - Mismatched `redirect_uri` at token fails (`invalid_grant`).
# - `client_id` mismatch at token fails (`invalid_grant`).
# - Disabled app between authorize and token fails (`invalid_grant`).
# - Unsupported `grant_type` fails (`unsupported_grant_type`).
#
# Shared builders (`create_test_app`, `create_test_role`, `grant`, `action`,
# `perm`, `make_authorize_params`, `s256_challenge`) live in
# `spec/support/oauth_helper.cr`.

describe "OAuth::Token", tags: ["db", "redis"] do
  before_each { redis_cleanup }
  after_each { redis_cleanup }
  before_each do
    with_db do |db|
      seed_app_doctypes(db)
      seed_iam_doctypes(db)
    end
  end

  it "issues an app JWT and stores request metadata on its session" do
    with_db do |db|
      _, client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")

      # Origin: issues an app JWT on the happy path
      # Origin: stores ip and user_agent on the issued app session
      verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
      challenge = s256_challenge(verifier)
      params = make_authorize_params(client_id, "https://app.example.com/cb",
        code_challenge: challenge, state: "st")
      issued_code = Facet::OAuth::Authorize.issue_code(db, account_id, params, "iam.Roles.reader")

      result = Facet::OAuth::Token.call(
        db,
        grant_type: "authorization_code",
        code: issued_code.code,
        redirect_uri: "https://app.example.com/cb",
        code_verifier: verifier,
        client_id: client_id,
        ip: "203.0.113.71",
        user_agent: "Mozilla/5.0 (X11; Linux x86_64) TestBrowser/1.0",
      )

      result.token_type.should eq("Bearer")
      result.expires_in.should be > 0
      result.access_token.should_not be_empty

      # JWT claims carry the user, the elected role, the app, and `typ: "app"`.
      decoded = Facet::IAM::JWT.decode(result.access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["sub"].as_s.should eq(account_id)
      decoded.payload["role"].as_s.should eq("iam.Roles.reader")
      decoded.payload["typ"].as_s.should eq("app")
      decoded.payload["app"]?.should_not be_nil
      decoded.payload["sid"]?.should_not be_nil

      sid = decoded.payload["sid"].as_s
      session = Facet::IAM::RedisSession.load(sid)
      session.should_not be_nil
      session.try(&.user_agent).should eq("Mozilla/5.0 (X11; Linux x86_64) TestBrowser/1.0")
      session.try(&.ip).should eq("203.0.113.71")
    end
  end

  it "answers invalid_request for missing parameters and unsupported_grant_type for an unsupported grant" do
    with_db do |db|
      # Origin: answers 400 invalid_request — not a 500 — when a required parameter is missing (B-24)
      # Every required parameter of the authorization_code grant, one at a
      # time. The raise escapes as the module's own `Token::Error` (400),
      # never the base `EndpointError` that used to bypass the route's
      # rescue and surface as `500 {"error": "Missing 'client_id'"}`.
      ex = expect_raises(Facet::OAuth::Token::Error, /Missing 'client_id'/) do
        Facet::OAuth::Token.call(db, grant_type: "authorization_code", code: "x", redirect_uri: "x", code_verifier: "x", client_id: nil)
      end
      ex.error_code.should eq("invalid_request")
      ex.status.should eq(400)

      ex2 = expect_raises(Facet::OAuth::Token::Error, /Missing 'client_id'/) do
        Facet::OAuth::Token.call(db, grant_type: "authorization_code", code: "x", redirect_uri: "x", code_verifier: "x", client_id: "")
      end
      ex2.status.should eq(400)

      ex3 = expect_raises(Facet::OAuth::Token::Error, /Missing 'code'/) do
        Facet::OAuth::Token.call(db, grant_type: "authorization_code", code: nil, redirect_uri: "x", code_verifier: "x", client_id: "x")
      end
      ex3.status.should eq(400)

      ex4 = expect_raises(Facet::OAuth::Token::Error, /Missing 'redirect_uri'/) do
        Facet::OAuth::Token.call(db, grant_type: "authorization_code", code: "x", redirect_uri: nil, code_verifier: "x", client_id: "x")
      end
      ex4.status.should eq(400)

      ex5 = expect_raises(Facet::OAuth::Token::Error, /Missing 'code_verifier'/) do
        Facet::OAuth::Token.call(db, grant_type: "authorization_code", code: "x", redirect_uri: "x", code_verifier: nil, client_id: "x")
      end
      ex5.status.should eq(400)

      # Origin: rejects unsupported grant_type
      redis_cleanup
      ex_unsupported = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "refresh_token", code: "c", redirect_uri: "u",
          code_verifier: "v", client_id: "cid")
      end
      ex_unsupported.error_code.should eq("unsupported_grant_type")
    end
  end

  it "rejects code replay with invalid_grant" do
    with_db do |db|
      _, client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")

      verifier = "verifier_one"
      challenge = s256_challenge(verifier)
      params = make_authorize_params(client_id, "https://app.example.com/cb",
        code_challenge: challenge, state: nil)
      issued = Facet::OAuth::Authorize.issue_code(db, account_id, params, "iam.Roles.reader")

      # First redemption succeeds; the code is consumed atomically.
      first_result = Facet::OAuth::Token.call(db,
        grant_type: "authorization_code", code: issued.code,
        redirect_uri: "https://app.example.com/cb",
        code_verifier: verifier, client_id: client_id)
      first_result.access_token.should_not be_empty

      # Second redemption must fail — the code no longer exists in the store.
      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")
    end
  end

  it "rejects PKCE, redirect_uri, and client_id mismatches with invalid_grant" do
    with_db do |db|
      # Origin: rejects wrong verifier with invalid_grant
      redis_cleanup
      _, wrong_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "wrong_reader", [oauth_perm("read", "crm.Contact")])
      wrong_account_id = create_test_account(db, email: "wrong-verifier@example.com",
        roles: ["iam.Roles.wrong_reader"], default_role: "iam.Roles.wrong_reader")
      wrong_verifier = "verifier_correct"
      wrong_params = make_authorize_params(wrong_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(wrong_verifier), state: nil)
      wrong_issued = Facet::OAuth::Authorize.issue_code(db, wrong_account_id, wrong_params, "iam.Roles.wrong_reader")

      wrong_ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: wrong_issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: "verifier_wrong", client_id: wrong_client_id)
      end
      wrong_ex.error_code.should eq("invalid_grant")

      # Origin: rejects a redirect_uri mismatch at token with invalid_grant
      redis_cleanup
      _, redirect_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "redirect_reader", [oauth_perm("read", "crm.Contact")])
      redirect_account_id = create_test_account(db, email: "redirect-mismatch@example.com",
        roles: ["iam.Roles.redirect_reader"], default_role: "iam.Roles.redirect_reader")
      redirect_verifier = "verifier_redirect"
      redirect_params = make_authorize_params(redirect_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(redirect_verifier), state: nil)
      redirect_issued = Facet::OAuth::Authorize.issue_code(db, redirect_account_id, redirect_params, "iam.Roles.redirect_reader")

      redirect_ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: redirect_issued.code,
          redirect_uri: "https://attacker.example.com/cb",
          code_verifier: redirect_verifier, client_id: redirect_client_id)
      end
      redirect_ex.error_code.should eq("invalid_grant")

      # Origin: rejects a client_id mismatch at token with invalid_grant
      redis_cleanup
      _, client_case_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "client_reader", [oauth_perm("read", "crm.Contact")])
      client_account_id = create_test_account(db, email: "client-mismatch@example.com",
        roles: ["iam.Roles.client_reader"], default_role: "iam.Roles.client_reader")
      client_verifier = "verifier_client"
      client_params = make_authorize_params(client_case_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(client_verifier), state: nil)
      client_issued = Facet::OAuth::Authorize.issue_code(db, client_account_id, client_params, "iam.Roles.client_reader")

      client_ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: client_issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: client_verifier, client_id: "client_someone_else")
      end
      client_ex.error_code.should eq("invalid_grant")
    end
  end

  it "rejects a disabled app at token time" do
    with_db do |db|
      app_id, client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")

      verifier = "verifier_disable"
      challenge = s256_challenge(verifier)
      params = make_authorize_params(client_id, "https://app.example.com/cb",
        code_challenge: challenge, state: nil)
      issued = Facet::OAuth::Authorize.issue_code(db, account_id, params, "iam.Roles.reader")

      # Disable the app between authorize and token. `Document::Update.call`
      # merges the patch over the existing projection (running the app.App
      # `update` Lua hook that enforces `slug` / `client_id` immutability).
      Facet::Document::Update.call(
        db, "app", "App", app_id,
        %({"status": "disabled"}),
        Facet::RBAC::AuthContext.system,
      )

      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")
    end
  end

  it "rejects inactive, status-less, and role-less accounts at token time" do
    with_db do |db|
      # Origin: rejects a disabled account at token time
      redis_cleanup
      _, disabled_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "disabled_reader", [oauth_perm("read", "crm.Contact")])
      disabled_account_id = create_test_account(db, email: "disabled@example.com",
        roles: ["iam.Roles.disabled_reader"], default_role: "iam.Roles.disabled_reader")
      disabled_verifier = "verifier_account_disabled"
      disabled_params = make_authorize_params(disabled_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(disabled_verifier), state: nil)
      disabled_issued = Facet::OAuth::Authorize.issue_code(db, disabled_account_id, disabled_params, "iam.Roles.disabled_reader")

      db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
        disabled_account_id, "disabled")

      disabled_ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: disabled_issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: disabled_verifier, client_id: disabled_client_id)
      end
      disabled_ex.error_code.should eq("invalid_grant")
      disabled_ex.message.to_s.should contain("Account is not active")

      # Origin: rejects a token when the account holds no status (fail closed)
      redis_cleanup
      _, no_status_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "no_status_reader", [oauth_perm("read", "crm.Contact")])
      no_status_account_id = create_test_account(db, email: "no-status@example.com",
        roles: ["iam.Roles.no_status_reader"], default_role: "iam.Roles.no_status_reader")
      no_status_verifier = "verifier_account_no_status"
      no_status_params = make_authorize_params(no_status_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(no_status_verifier), state: nil)
      no_status_issued = Facet::OAuth::Authorize.issue_code(db, no_status_account_id, no_status_params, "iam.Roles.no_status_reader")

      db.exec("UPDATE projections SET content = content - 'status' " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1", no_status_account_id)

      no_status_ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: no_status_issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: no_status_verifier, client_id: no_status_client_id)
      end
      no_status_ex.error_code.should eq("invalid_grant")
      no_status_ex.message.to_s.should contain("Account is not active")

      # Origin: rejects a token when the account lost the elected role
      redis_cleanup
      _, removed_role_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "removed_role_reader", [oauth_perm("read", "crm.Contact")])
      removed_role_account_id = create_test_account(db, email: "role-removed@example.com",
        roles: ["iam.Roles.removed_role_reader"], default_role: "iam.Roles.removed_role_reader")
      removed_role_verifier = "verifier_account_role_removed"
      removed_role_params = make_authorize_params(removed_role_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(removed_role_verifier), state: nil)
      removed_role_issued = Facet::OAuth::Authorize.issue_code(db, removed_role_account_id, removed_role_params, "iam.Roles.removed_role_reader")

      db.exec("UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1", removed_role_account_id)

      removed_role_ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: removed_role_issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: removed_role_verifier, client_id: removed_role_client_id)
      end
      removed_role_ex.error_code.should eq("invalid_grant")
      removed_role_ex.message.to_s.should contain("no longer assigned")
    end
  end

  it "rejects when the elected role is no longer usable after a grant change" do
    with_db do |db|
      app_id, client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")

      verifier = "verifier_widen"
      challenge = s256_challenge(verifier)
      params = make_authorize_params(client_id, "https://app.example.com/cb",
        code_challenge: challenge, state: nil)
      issued = Facet::OAuth::Authorize.issue_code(db, account_id, params, "iam.Roles.reader")

      # Narrow the grant post-authorize so the role no longer satisfies the
      # required action — `role_usable?` returns false at token time. The
      # patch replaces `grants` wholesale (Document::Update merges over the
      # projection content but the new field overwrites the old).
      narrowed_json = [oauth_grant("hr.Employee", [oauth_action("read", required: true)])].to_json
      Facet::Document::Update.call(
        db, "app", "App", app_id,
        %({"grants": #{narrowed_json}}),
        Facet::RBAC::AuthContext.system,
      )

      ex = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: client_id)
      end
      ex.error_code.should eq("invalid_grant")
    end
  end

  # B-270: `grants` is optional on `app.App`. At token time the shared helper
  # must answer `[]` for an app whose content has no `grants` key — the same
  # answer it gives for `grants: []` — instead of failing on the SQL NULL
  # column.
  it "treats a missing grants key exactly like grants: [] at token time (B-270)" do
    with_db do |db|
      _, control_client = create_test_app(db, "grants-empty")
      missing_id, missing_client = create_test_app(db, "grants-absent")
      db.exec(
        "UPDATE projections SET content = content - 'grants' " \
        "WHERE id = $1 AND deleted_at IS NULL",
        missing_id,
      )
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")

      verifier = "verifier_no_grants_key"
      challenge = s256_challenge(verifier)

      # Control: an empty grants array resolves an empty effective scope, so
      # the redemption answers invalid_grant (400).
      control_code = Facet::OAuth::Authorize.issue_code(db, account_id,
        make_authorize_params(control_client, "https://app.example.com/cb",
          code_challenge: challenge, state: nil), "iam.Roles.reader")
      ex_control = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: control_code.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: control_client)
      end
      ex_control.error_code.should eq("invalid_grant")
      ex_control.status.should eq(400)

      # The missing-key app must answer the same way — never a 500.
      missing_code = Facet::OAuth::Authorize.issue_code(db, account_id,
        make_authorize_params(missing_client, "https://app.example.com/cb",
          code_challenge: challenge, state: nil), "iam.Roles.reader")
      ex_missing = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: missing_code.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: missing_client)
      end
      ex_missing.error_code.should eq("invalid_grant")
      ex_missing.status.should eq(400)
    end
  end

  it "marks DPoP proofs at issuance and rejects replay on a later exchange" do
    with_db do |db|
      # Origin: does not consume the code when the DPoP proof fails — the same code exchanges after a corrected proof (B-55)
      redis_cleanup
      _, client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
      verifier = "verifier_dpop_recover"
      challenge = s256_challenge(verifier)
      params = make_authorize_params(client_id, "https://app.example.com/cb",
        code_challenge: challenge, state: nil)
      issued = Facet::OAuth::Authorize.issue_code(db, account_id, params, "iam.Roles.reader")

      htu = "https://localhost:3000/OAuth/token"
      pair = dpop_key_pair

      # First attempt: the proof names a different URL — the `htu` claim
      # fails (`invalid_claim`) and the code must survive the failure.
      wrong_proof = sign_dpop_proof(pair, htm: "POST", htu: "https://attacker.example.com/OAuth/token")
      ex = expect_raises(Facet::OAuth::Token::Error, /htu mismatch/) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: client_id,
          dpop_proof: wrong_proof, htu: htu)
      end
      ex.error_code.should eq("invalid_claim")
      ex.status.should eq(400)

      # Retry with the same code and a correct proof — the exchange
      # succeeds and the token is DPoP-bound to the proof's key.
      good_proof = sign_dpop_proof(pair, htm: "POST", htu: htu)
      result = Facet::OAuth::Token.call(db,
        grant_type: "authorization_code", code: issued.code,
        redirect_uri: "https://app.example.com/cb",
        code_verifier: verifier, client_id: client_id,
        dpop_proof: good_proof, htu: htu)
      result.token_type.should eq("DPoP")

      decoded = Facet::IAM::JWT.decode(result.access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["cnf"].as_h["jkt"].as_s.should eq(pair.jkt)

      # Origin: marks the proof at the hoisted verification — a reused jti on a later exchange fails as a replay (B-55)
      redis_cleanup
      _, replay_client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "replay_reader", [oauth_perm("read", "crm.Contact")])
      replay_account_id = create_test_account(db, email: "dpop-replay@example.com",
        roles: ["iam.Roles.replay_reader"], default_role: "iam.Roles.replay_reader")
      replay_verifier = "verifier_dpop_replay"
      replay_params = make_authorize_params(replay_client_id, "https://app.example.com/cb",
        code_challenge: s256_challenge(replay_verifier), state: nil)

      replay_htu = "https://localhost:3000/OAuth/token"
      replay_pair = dpop_key_pair
      replay_proof = sign_dpop_proof(replay_pair, htm: "POST", htu: replay_htu)

      # The first exchange consumes its code with the proof; the hoisted
      # verification marks `(jkt, jti)` in the replay cache.
      replay_issued1 = Facet::OAuth::Authorize.issue_code(db, replay_account_id, replay_params, "iam.Roles.replay_reader")
      first_replay_result = Facet::OAuth::Token.call(db,
        grant_type: "authorization_code", code: replay_issued1.code,
        redirect_uri: "https://app.example.com/cb",
        code_verifier: replay_verifier, client_id: replay_client_id,
        dpop_proof: replay_proof, htu: replay_htu)
      first_replay_result.token_type.should eq("DPoP")

      # A second exchange reusing the same proof (same `jti`) fails as a
      # replay — the hoisted pass is the only verification, and it registers.
      replay_issued2 = Facet::OAuth::Authorize.issue_code(db, replay_account_id, replay_params, "iam.Roles.replay_reader")
      replay_ex = expect_raises(Facet::OAuth::Token::Error, /replay/) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: replay_issued2.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: replay_verifier, client_id: replay_client_id,
          dpop_proof: replay_proof, htu: replay_htu)
      end
      replay_ex.error_code.should eq("invalid_dpop_proof")
    end
  end

  it "does not consume an MCP resource-bound code when the DPoP proof fails — the same code exchanges after a corrected proof (B-55)" do
    with_db do |db|
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      client_id = create_test_mcp_client(db)

      resource = Facet::MCP.resource_identifier("iam.Roles.editor")
      verifier = "verifier_mcp_recover"
      params = Facet::OAuth::Authorize.parse_params(
        client_id: client_id,
        redirect_uri: "http://localhost:4004/callback",
        state: nil,
        code_challenge: s256_challenge(verifier),
        code_challenge_method: "S256",
        scope: nil,
        resource: resource,
      )
      issued = Facet::OAuth::Authorize.issue_mcp_code(db, account_id, params, "iam.Roles.editor")

      htu = "https://localhost:3000/OAuth/token"
      pair = dpop_key_pair

      wrong_proof = sign_dpop_proof(pair, htm: "POST", htu: "https://attacker.example.com/OAuth/token")
      ex = expect_raises(Facet::OAuth::Token::Error, /htu mismatch/) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: issued.code,
          redirect_uri: "http://localhost:4004/callback",
          code_verifier: verifier, client_id: client_id,
          dpop_proof: wrong_proof, htu: htu)
      end
      ex.error_code.should eq("invalid_claim")

      good_proof = sign_dpop_proof(pair, htm: "POST", htu: htu)
      result = Facet::OAuth::Token.call(db,
        grant_type: "authorization_code", code: issued.code,
        redirect_uri: "http://localhost:4004/callback",
        code_verifier: verifier, client_id: client_id,
        dpop_proof: good_proof, htu: htu)
      result.token_type.should eq("DPoP")

      # The MCP access token carries `aud` = resource; the threaded
      # thumbprint lands on the session (the MCP payload itself carries no
      # `cnf` claim).
      decoded = Facet::IAM::JWT.decode(result.access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["aud"].as_s.should eq(resource)
      session_id = result.refresh_token.split('.', 2)[0]
      loaded = Facet::IAM::RedisSession.load(session_id).not_nil!
      loaded.dpop_jkt.should eq(pair.jkt)
    end
  end

  it "answers 500 when a proof is presented but the caller provides no htu (contract unchanged, B-55)" do
    with_db do |db|
      _, client_id = create_test_app(db, "test-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db, roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")

      verifier = "verifier_no_htu"
      challenge = s256_challenge(verifier)
      params = make_authorize_params(client_id, "https://app.example.com/cb",
        code_challenge: challenge, state: nil)
      issued = Facet::OAuth::Authorize.issue_code(db, account_id, params, "iam.Roles.reader")

      # A caller contract violation — the route always reconstructs `htu`,
      # so a missing one is a 500, not an RFC 6749 error. With the B-55
      # hoist the check now runs before the code is looked up.
      pair = dpop_key_pair
      proof = sign_dpop_proof(pair, htm: "POST", htu: "https://localhost:3000/OAuth/token")
      ex = expect_raises(Facet::OAuth::Token::Error, /htu not provided/) do
        Facet::OAuth::Token.call(db,
          grant_type: "authorization_code", code: issued.code,
          redirect_uri: "https://app.example.com/cb",
          code_verifier: verifier, client_id: client_id,
          dpop_proof: proof, htu: nil)
      end
      ex.status.should eq(500)
    end
  end
end
