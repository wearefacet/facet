# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../../src/oauth/authorize"
require "../../src/oauth/token"
require "../../src/oauth/device_store"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/oauth_helper"
require "../support/doctype_helper"

HTTPTest.init

# Regression coverage for the consent-route identity gate.
#
# `OAuth::Routes.current_account_id` reads the browser session itself (these
# routes are public, so `AuthHandler` never runs its `typ`/`aud` filters on
# them). It must accept a **human browser-session token only**: an app token
# (`typ: "app"`) or a preview token (`typ: "preview"`) is a machine credential
# minted for a third party, and an `aud`-bearing token is an MCP resource
# token.
#
# The blocker this pins: before the gate, any token Facet signed — including a
# third-party app's token — was accepted as the user's consent. An app could
# start a `facet-cli` device flow (public endpoint), approve its own code with
# the stolen app token, and mint a `facet-cli` session electing any role the
# user holds — escaping the app's own grant subset entirely. The same helper
# backs `GET`/`POST /OAuth/authorize`.

# Creates an `app.App` with the given slug and grants, returning
# `{doc_id, client_id}`. The slug is fixed (not suffixed) so the device flow's
# `Device.ALLOWED_SLUGS` check admits `facet-cli`.
private def consent_gate_app(db, slug, grants) : {String, String}
  content = {
    slug:            slug,
    name:            slug,
    description:     "x",
    client_type:     "public",
    redirect_uris:   ["https://#{slug}.example.com/cb"],
    allowed_origins: ["https://#{slug}.example.com"],
    status:          "active",
    no_launcher:     false,
    grants:          grants,
    owner_id:        nil,
    host:            nil,
  }.to_json
  result = Facet::Document::Create.call(db, "app", "App", content, Facet::RBAC::AuthContext.system)
  raise "app: #{result.inspect}" unless result.is_a?(Facet::Document::Create::Result)
  {result.projection.id, result.projection.content["client_id"].as_s}
end

# Signs a preview-mode capability token (`typ: "preview"`) for the account,
# bound to *preview_domain*.
private def sign_consent_preview_token(account_id : String, role : String, preview_domain : String) : String
  payload, _exp = Facet::IAM::JWT.build_preview_payload(
    account_id: account_id,
    sid: Random::Secure.urlsafe_base64(24),
    role: role,
    preview_domain: preview_domain,
  )
  Facet::IAM::JWT.sign(payload, Facet::IAM::TokenEmitter.signing_key, Facet::IAM::TokenEmitter.kid)
end

describe "OAuth — consent routes reject machine tokens", tags: ["db", "redis"] do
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

  it "refuses an app token as the user's consent on POST /OAuth/device/approve" do
    with_db do |db|
      cli_id, cli_client = consent_gate_app(db, "facet-cli",
        [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update")])])
      _evil_id, evil_client = consent_gate_app(db, "evil-widget",
        [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "editor", [oauth_perm("read", "crm.Contact"), oauth_perm("update", "crm.Contact")])
      account_id = create_test_account(db,
        email: "victim@example.com", password: "pw-123456",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")

      # The token the victim's consent gave the evil app (no DPoP proof → unbound).
      evil = Facet::OAuth::Token.issue_for_app(db, evil_client, account_id, "iam.Roles.editor", nil)

      # The evil app starts a facet-cli device flow on its own.
      issued = Facet::OAuth::DeviceStore.issue(
        client_id: cli_client, app_id: cli_id, requester_ip: nil, requester_ua: nil)

      headers = bearer_headers(evil.access_token)
      headers["Content-Type"] = "application/json"
      resp = call_api(HTTP::Request.new("POST", "/OAuth/device/approve", headers: headers,
        body: {user_code: issued.user_code, role: "iam.Roles.editor"}.to_json))

      # The app token is not a browser session — the route answers 401 and the
      # device record stays pending, so no `facet-cli` token can be minted.
      assert_http_status(resp, 401)
      record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
      record.try(&.status).should eq(Facet::OAuth::DeviceStore::STATUS_PENDING)
      record.try(&.account_id).should be_nil
    end
  end

  it "refuses an app token on GET /OAuth/authorize (bounces to login)" do
    with_db do |db|
      _app_id, client_id = consent_gate_app(db, "evil-widget",
        [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "editor", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db,
        email: "victim@example.com", password: "pw-123456",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      evil = Facet::OAuth::Token.issue_for_app(db, client_id, account_id, "iam.Roles.editor", nil)

      query = URI::Params.encode({
        "response_type"         => "code",
        "client_id"             => client_id,
        "redirect_uri"          => "https://evil-widget.example.com/cb",
        "code_challenge"        => "challenge",
        "code_challenge_method" => "S256",
      })
      headers = bearer_headers(evil.access_token)
      headers["Accept"] = "application/json"
      resp = call_api(HTTP::Request.new("GET", "/OAuth/authorize?#{query}", headers: headers))

      # No browser session → the login bounce, never a consent payload.
      assert_http_status(resp, 302)
      resp.headers["Location"].should start_with("/Login?redirectTo=")
    end
  end

  it "refuses an app token on POST /OAuth/authorize (bounces to login)" do
    with_db do |db|
      _app_id, client_id = consent_gate_app(db, "evil-widget",
        [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "editor", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db,
        email: "victim@example.com", password: "pw-123456",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      evil = Facet::OAuth::Token.issue_for_app(db, client_id, account_id, "iam.Roles.editor", nil)

      body = URI::Params.encode({
        "response_type"         => "code",
        "client_id"             => client_id,
        "redirect_uri"          => "https://evil-widget.example.com/cb",
        "code_challenge"        => "challenge",
        "code_challenge_method" => "S256",
        "role"                  => "iam.Roles.editor",
      })
      headers = bearer_headers(evil.access_token)
      headers["Content-Type"] = "application/x-www-form-urlencoded"
      resp = call_api(HTTP::Request.new("POST", "/OAuth/authorize", headers: headers, body: body))

      # 303 (not 302) — the browser re-issues the return trip as a GET.
      assert_http_status(resp, 303)
      resp.headers["Location"].should start_with("/Login?redirectTo=")
    end
  end

  it "refuses a preview token on POST /OAuth/device/approve" do
    with_db do |db|
      cli_id, cli_client = consent_gate_app(db, "facet-cli",
        [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "editor", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db,
        email: "victim@example.com", password: "pw-123456",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")

      # A live draft domain so `AuthHandler` accepts the preview token — the
      # rejection under test is `current_account_id`'s `typ` gate, not the
      # preview-context builder.
      draft = "_draft_#{Facet::Util::ScriptHelpers.ulid.downcase[0..8]}"
      Facet::Mutation::Client.create(db, "core", "Domain",
        doc_id: draft, content: %({"draft": true}), actioner_id: "system:test")

      issued = Facet::OAuth::DeviceStore.issue(
        client_id: cli_client, app_id: cli_id, requester_ip: nil, requester_ua: nil)

      headers = bearer_headers(sign_consent_preview_token(account_id, "iam.Roles.editor", draft))
      headers["Content-Type"] = "application/json"
      resp = call_api(HTTP::Request.new("POST", "/OAuth/device/approve", headers: headers,
        body: {user_code: issued.user_code, role: "iam.Roles.editor"}.to_json))

      assert_http_status(resp, 401)
      Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
        .try(&.status).should eq(Facet::OAuth::DeviceStore::STATUS_PENDING)
    end
  end

  it "still accepts a real browser session token (no over-restriction)" do
    with_db do |db|
      cli_id, cli_client = consent_gate_app(db, "facet-cli",
        [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      create_test_account(db,
        email: "cliflow@example.com", password: "cli-password",
        roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
      session = login_token("cliflow@example.com", "cli-password")

      issued = Facet::OAuth::DeviceStore.issue(
        client_id: cli_client, app_id: cli_id, requester_ip: nil, requester_ua: nil)

      headers = bearer_headers(session)
      headers["Content-Type"] = "application/json"
      resp = call_api(HTTP::Request.new("POST", "/OAuth/device/approve", headers: headers,
        body: {user_code: issued.user_code, role: "iam.Roles.reader"}.to_json))

      assert_http_status(resp, 204)
      record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
      record.try(&.status).should eq(Facet::OAuth::DeviceStore::STATUS_APPROVED)
      record.try(&.role_id).should eq("iam.Roles.reader")
    end
  end
end
