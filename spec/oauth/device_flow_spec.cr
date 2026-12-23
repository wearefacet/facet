# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../../src/oauth/authorize"
require "../../src/oauth/code_store"
require "../../src/oauth/device_store"
require "../../src/oauth/discovery"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/oauth_helper"
require "../support/doctype_helper"

HTTPTest.init

# RFC 8628 device authorization grant — full HTTP flow.
#
# Covers:
# - The device_authorization response shape, and `unauthorized_client` for
#   an unknown client and a client whose slug is outside `Device.ALLOWED_SLUGS`.
# - The CLI poll cycle: `authorization_pending`, `slow_down`, and the
#   approved redemption.
# - The browser leg: lookup (consent payload + requester fields), approve
#   (204), deny (`access_denied` on every later poll).
# - The issued token is a real app session: `/Api/iam/me` accepts it, and
#   the self-service key routes refuse it with `403` (app-scoped credentials
#   cannot mint unscoped keys).
# - The error contract: wrong client, unknown device code, unheld role,
#   second decision, single-use redemption, missing parameters.
# - Session + CSRF on the browser routes.
#
# The Kemal chain runs fully via `call_api`, with the AuthHandler enabled —
# the same harness `oauth_flow_spec.cr` uses.

# Creates the `facet-cli` app — the one slug `Device.ALLOWED_SLUGS` admits.
# The create hook assigns the client_id; read it back from the projection.
private def create_cli_app(db, client_type = "public") : {String, String}
  content = {
    slug:            "facet-cli",
    name:            "Facet CLI",
    description:     "The first-party command line client.",
    client_type:     client_type,
    redirect_uris:   ["https://app.example.com/cb"],
    allowed_origins: ["https://app.example.com"],
    status:          "active",
    no_launcher:     false,
    grants:          [oauth_grant("crm.Contact", [oauth_action("read", required: true)])],
    owner_id:        nil,
    host:            nil,
  }.to_json
  result = Facet::Document::Create.call(db, "app", "App", content, Facet::RBAC::AuthContext.system)
  raise "Failed to create facet-cli app: #{result.inspect}" unless result.is_a?(Facet::Document::Create::Result)
  {result.projection.id, result.projection.content["client_id"].as_s}
end

# Seeds the full device-flow world: the facet-cli app, one usable role, an
# account holding it, and a logged-in browser session.
private def seed_cli_world(db, email = "cliflow@example.com", password = "cli-password")
  app_id, client_id = create_cli_app(db)
  create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
  account_id = create_test_account(db,
    email: email, password: password,
    roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
  session = login_token(email, password)
  {app_id: app_id, client_id: client_id, account_id: account_id, session: session}
end

# POST /OAuth/device_authorization with a form body, as the CLI sends it.
private def device_post_authorization(body_string : String) : HTTP::Client::Response
  headers = HTTP::Headers{
    "Content-Type" => "application/x-www-form-urlencoded",
    "User-Agent"   => "facet-cli/1.0",
  }
  call_api(HTTP::Request.new("POST", "/OAuth/device_authorization",
    headers: headers, body: body_string))
end

# POST /OAuth/token for the device grant, as the CLI sends it.
private def device_post_token(body_string : String) : HTTP::Client::Response
  headers = HTTP::Headers{
    "Content-Type" => "application/x-www-form-urlencoded",
    "User-Agent"   => "facet-cli/1.0",
  }
  request = HTTP::Request.new("POST", "/OAuth/token", headers: headers, body: body_string)
  request.remote_address = Socket::IPAddress.new("203.0.113.73", 50000)
  call_api(request)
end

# POST a JSON body to a device browser route with the session's bearer token.
private def device_post_json(path : String, session : String, body_string : String) : HTTP::Client::Response
  headers = bearer_headers(session)
  headers["Content-Type"] = "application/json"
  call_api(HTTP::Request.new("POST", path, headers: headers, body: body_string))
end

# The device-grant token request body for one issued device code.
private def device_poll_body(device_code : String, client_id : String) : String
  URI::Params.encode({
    "grant_type"  => "urn:ietf:params:oauth:grant-type:device_code",
    "device_code" => device_code,
    "client_id"   => client_id,
  })
end

describe "OAuth — device authorization flow (RFC 8628)", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    cleanup_device_redis
    Facet::HTTP::AuthHandler.enabled = true
    Facet::OAuth::OriginCache.reset
    begin
      example.run
    ensure
      Facet::HTTP::AuthHandler.enabled = false
      Facet::OAuth::OriginCache.reset
      redis_cleanup
      cleanup_device_redis
    end
  end

  before_each do
    with_db do |db|
      seed_app_doctypes(db)
      seed_iam_doctypes(db)
    end
  end

  it "runs the full flow: issue → pending poll → slow_down → lookup → approve → token → API" do
    with_db do |db|
      world = seed_cli_world(db)

      # 1. The CLI starts the flow.
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      assert_http_status(resp, 200)
      authz = JSON.parse(resp.body)
      device_code = authz["device_code"].as_s
      user_code = authz["user_code"].as_s
      device_code.should_not be_empty
      user_code.should match(/\A[BCDFGHJKLMNPQRSTVWXZ]{4}-[BCDFGHJKLMNPQRSTVWXZ]{4}\z/)
      authz["verification_uri"].as_s.should eq("#{Facet::OAuth::Discovery.issuer}/OAuthDevice")
      authz["verification_uri_complete"].as_s.should eq(
        authz["verification_uri"].as_s + "?user_code=" + user_code)
      authz["expires_in"].as_i.should eq(600)
      authz["interval"].as_i.should eq(5)

      poll_body = device_poll_body(device_code, world[:client_id])

      # 2. The CLI polls while the user has not decided.
      pending = device_post_token(poll_body)
      assert_http_status(pending, 400)
      JSON.parse(pending.body)["error"].as_s.should eq("authorization_pending")

      # 3. An immediate second poll breaks the interval → slow_down.
      slow = device_post_token(poll_body)
      assert_http_status(slow, 400)
      JSON.parse(slow.body)["error"].as_s.should eq("slow_down")

      # 4. The user opens the verification URL; the frontend looks the code
      #    up (lowercase with the dash — normalization must accept it).
      lookup = device_post_json("/OAuth/device/lookup", world[:session],
        %({"user_code": #{user_code.downcase.to_json}}))
      assert_http_status(lookup, 200)
      payload = JSON.parse(lookup.body)
      payload["app"]["client_id"].as_s.should eq(world[:client_id])
      payload["app"]["slug"].as_s.should eq("facet-cli")
      payload["app"]["status"].as_s.should eq("active")
      payload["roles"].as_a.size.should eq(1)
      payload["roles"][0]["role_id"].as_s.should eq("iam.Roles.reader")
      payload["state"].raw.should be_nil
      payload["requested_scope"].raw.should be_nil
      payload["requester_ua"].as_s.should eq("facet-cli/1.0")
      payload["requester_ip"].raw.should be_nil # the harness has no remote address
      payload["expires_at"].as_s.should_not be_empty

      # 5. The user approves the elected role.
      approve = device_post_json("/OAuth/device/approve", world[:session],
        %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"}))
      assert_http_status(approve, 204)

      # 6. The next poll redeems the approval and issues the app token.
      granted = device_post_token(poll_body)
      assert_http_status(granted, 200)
      token_json = JSON.parse(granted.body)
      access_token = token_json["access_token"].as_s
      access_token.should_not be_empty
      token_json["token_type"].as_s.should eq("Bearer")
      token_json["refresh_token"].as_s.should_not be_empty

      decoded = Facet::IAM::JWT.decode(access_token, Facet::IAM::TokenEmitter.keys)
      decoded.payload["typ"].as_s.should eq("app")
      decoded.payload["sub"].as_s.should eq(world[:account_id])
      decoded.payload["role"].as_s.should eq("iam.Roles.reader")
      decoded.payload["app"]?.should_not be_nil
      decoded.payload["sid"]?.should_not be_nil
      sid = decoded.payload["sid"].as_s
      session = Facet::IAM::RedisSession.load(sid)
      session.should_not be_nil
      session.try(&.user_agent).should eq("facet-cli/1.0")
      session.try(&.ip).should eq("203.0.113.73")

      # 7. The token is a real app session: it reads the account, while the
      #    self-service key route refuses the app-scoped credential (403).
      me = call_api(HTTP::Request.new("GET", "/Api/iam/me",
        headers: bearer_headers(access_token)))
      assert_http_status(me, 200)
      keys = call_api(HTTP::Request.new("POST", "/Api/iam/keys",
        headers: bearer_headers(access_token),
        body: %({"name": "device-flow-key", "role": "iam.Roles.reader"})))
      assert_http_status(keys, 403)
      JSON.parse(keys.body)["error"].as_s.should eq("Forbidden")
    end
  end

  it "answers unauthorized_client for an unknown client, a missing param, and a slug outside the allow-list" do
    unknown = device_post_authorization(URI::Params.encode({"client_id" => "client_unknown"}))
    assert_http_status(unknown, 400)
    JSON.parse(unknown.body)["error"].as_s.should eq("unauthorized_client")

    missing = device_post_authorization("")
    assert_http_status(missing, 400)
    JSON.parse(missing.body)["error"].as_s.should eq("unauthorized_client")

    with_db do |db|
      _, other_client = create_test_app(db, "other-app")
      not_allowed = device_post_authorization(URI::Params.encode({"client_id" => other_client}))
      assert_http_status(not_allowed, 400)
      JSON.parse(not_allowed.body)["error"].as_s.should eq("unauthorized_client")
    end
  end

  it "refuses a confidential client and a resource parameter" do
    with_db do |db|
      # Same allowed slug, wrong client type: the admission check folds the
      # failure into the same non-disclosing body.
      _, confidential_client = create_cli_app(db, client_type: "confidential")
      confidential = device_post_authorization(URI::Params.encode({"client_id" => confidential_client}))
      assert_http_status(confidential, 400)
      JSON.parse(confidential.body)["error"].as_s.should eq("unauthorized_client")
    end

    # The device flow has no MCP branch: a resource parameter is refused
    # before the client is even resolved, so no app is needed here.
    with_resource = device_post_authorization(URI::Params.encode({
      "client_id" => "client_unknown",
      "resource"  => "https://facet.example.tld/Api/_mcp/reader",
    }))
    assert_http_status(with_resource, 400)
    JSON.parse(with_resource.body)["error"].as_s.should eq("invalid_target")
  end

  it "keeps the denial final: access_denied on every later poll, second deny → 409" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s
      device_code = JSON.parse(resp.body)["device_code"].as_s

      denied = device_post_json("/OAuth/device/deny", world[:session],
        %({"user_code": #{user_code.to_json}}))
      assert_http_status(denied, 204)

      poll_body = device_poll_body(device_code, world[:client_id])
      first = device_post_token(poll_body)
      assert_http_status(first, 400)
      JSON.parse(first.body)["error"].as_s.should eq("access_denied")

      # The record stays: a retry sees the same refusal, never a misleading
      # expired_token.
      second = device_post_token(poll_body)
      assert_http_status(second, 400)
      JSON.parse(second.body)["error"].as_s.should eq("access_denied")

      again = device_post_json("/OAuth/device/deny", world[:session],
        %({"user_code": #{user_code.to_json}}))
      assert_http_status(again, 409)
      JSON.parse(again.body)["error"].as_s.should eq("already_decided")
    end
  end

  it "rejects a wrong client_id at the token endpoint with invalid_grant" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      device_code = JSON.parse(resp.body)["device_code"].as_s

      wrong = device_post_token(device_poll_body(device_code, "client_someone_else"))
      assert_http_status(wrong, 400)
      JSON.parse(wrong.body)["error"].as_s.should eq("invalid_grant")
    end
  end

  it "answers expired_token for an unknown device code" do
    with_db do |db|
      world = seed_cli_world(db)
      unknown = device_post_token(device_poll_body("no_such_device_code", world[:client_id]))
      assert_http_status(unknown, 400)
      JSON.parse(unknown.body)["error"].as_s.should eq("expired_token")
    end
  end

  it "answers invalid_request for a missing device_code or client_id" do
    with_db do |db|
      world = seed_cli_world(db)
      no_code = device_post_token(URI::Params.encode({
        "grant_type" => "urn:ietf:params:oauth:grant-type:device_code",
        "client_id"  => world[:client_id],
      }))
      assert_http_status(no_code, 400)
      JSON.parse(no_code.body)["error"].as_s.should eq("invalid_request")

      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      device_code = JSON.parse(resp.body)["device_code"].as_s
      no_client = device_post_token(URI::Params.encode({
        "grant_type"  => "urn:ietf:params:oauth:grant-type:device_code",
        "device_code" => device_code,
      }))
      assert_http_status(no_client, 400)
      JSON.parse(no_client.body)["error"].as_s.should eq("invalid_request")
    end
  end

  it "answers 422 invalid_role for a role the account does not hold, and keeps the record pending" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s
      device_code = JSON.parse(resp.body)["device_code"].as_s

      bad_role = device_post_json("/OAuth/device/approve", world[:session],
        %({"user_code": #{user_code.to_json}, "role": "iam.Roles.other"}))
      assert_http_status(bad_role, 422)
      JSON.parse(bad_role.body)["error"].as_s.should eq("invalid_role")

      # The failed election did not consume the decision.
      pending = device_post_token(device_poll_body(device_code, world[:client_id]))
      JSON.parse(pending.body)["error"].as_s.should eq("authorization_pending")

      good = device_post_json("/OAuth/device/approve", world[:session],
        %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"}))
      assert_http_status(good, 204)
    end
  end

  it "answers 409 already_decided on a second approve" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s
      body = %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"})

      first = device_post_json("/OAuth/device/approve", world[:session], body)
      assert_http_status(first, 204)

      second = device_post_json("/OAuth/device/approve", world[:session], body)
      assert_http_status(second, 409)
      JSON.parse(second.body)["error"].as_s.should eq("already_decided")
    end
  end

  it "keeps the approval single-use: a second redeem after the grant answers expired_token" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s
      device_code = JSON.parse(resp.body)["device_code"].as_s
      poll_body = device_poll_body(device_code, world[:client_id])

      approve = device_post_json("/OAuth/device/approve", world[:session],
        %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"}))
      assert_http_status(approve, 204)

      granted = device_post_token(poll_body)
      assert_http_status(granted, 200)

      replay = device_post_token(poll_body)
      assert_http_status(replay, 400)
      JSON.parse(replay.body)["error"].as_s.should eq("expired_token")
    end
  end

  it "rejects redemption when the account is disabled before the poll" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s
      device_code = JSON.parse(resp.body)["device_code"].as_s

      approve = device_post_json("/OAuth/device/approve", world[:session],
        %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"}))
      assert_http_status(approve, 204)

      db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1",
        world[:account_id], "disabled")

      denied = device_post_token(device_poll_body(device_code, world[:client_id]))
      assert_http_status(denied, 400)
      JSON.parse(denied.body)["error"].as_s.should eq("invalid_grant")
    end
  end

  it "rejects redemption when the account lost the role before the poll" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s
      device_code = JSON.parse(resp.body)["device_code"].as_s

      approve = device_post_json("/OAuth/device/approve", world[:session],
        %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"}))
      assert_http_status(approve, 204)

      db.exec("UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1", world[:account_id])

      denied = device_post_token(device_poll_body(device_code, world[:client_id]))
      assert_http_status(denied, 400)
      JSON.parse(denied.body)["error"].as_s.should eq("invalid_grant")
    end
  end

  it "answers 401 for an unauthenticated lookup, approve, and deny" do
    with_db do |db|
      seed_cli_world(db)
      no_auth_headers = HTTP::Headers{"Content-Type" => "application/json"}

      lookup = call_api(HTTP::Request.new("POST", "/OAuth/device/lookup",
        headers: no_auth_headers, body: %({"user_code": "BCDF-GHJK"})))
      assert_http_status(lookup, 401)
      JSON.parse(lookup.body)["error"].as_s.should eq("Authentication required")

      approve = call_api(HTTP::Request.new("POST", "/OAuth/device/approve",
        headers: no_auth_headers, body: %({"user_code": "BCDF-GHJK", "role": "iam.Roles.reader"})))
      assert_http_status(approve, 401)
      JSON.parse(approve.body)["error"].as_s.should eq("Authentication required")

      deny = call_api(HTTP::Request.new("POST", "/OAuth/device/deny",
        headers: no_auth_headers, body: %({"user_code": "BCDF-GHJK"})))
      assert_http_status(deny, 401)
      JSON.parse(deny.body)["error"].as_s.should eq("Authentication required")
    end
  end

  it "requires CSRF on approve and deny when the session rides the cookie" do
    with_db do |db|
      world = seed_cli_world(db)
      resp = device_post_authorization(URI::Params.encode({"client_id" => world[:client_id]}))
      user_code = JSON.parse(resp.body)["user_code"].as_s

      # The cookie is the ambient credential the CSRF defense exists for.
      # call_api_raw omits the default X-Requested-With header.
      cookie_headers = HTTP::Headers{
        "Content-Type" => "application/json",
        "Cookie"       => "auth_token=#{world[:session]}",
      }
      approve = call_api_raw(HTTP::Request.new("POST", "/OAuth/device/approve",
        headers: cookie_headers,
        body: %({"user_code": #{user_code.to_json}, "role": "iam.Roles.reader"})))
      assert_http_status(approve, 403)

      deny = call_api_raw(HTTP::Request.new("POST", "/OAuth/device/deny",
        headers: cookie_headers, body: %({"user_code": #{user_code.to_json}})))
      assert_http_status(deny, 403)
    end
  end
end

describe "OAuth::Discovery — device grant metadata" do
  it "advertises the device authorization endpoint and the device_code grant type" do
    metadata = Facet::OAuth::Discovery.metadata
    metadata["device_authorization_endpoint"].as_s.should eq(
      "#{Facet::OAuth::Discovery.issuer}/OAuth/device_authorization")

    grants = metadata["grant_types_supported"].as_a.map(&.as_s)
    grants.should contain("urn:ietf:params:oauth:grant-type:device_code")
    grants.should contain("authorization_code")
    grants.should contain("refresh_token")
  end
end
