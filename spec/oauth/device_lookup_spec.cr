# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../../src/oauth/authorize"
require "../../src/oauth/device_store"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/oauth_helper"
require "../support/doctype_helper"

HTTPTest.init

# Device-flow browser routes — the lookup endpoint's non-disclosure and
# rate-limit contract, and the requester fields on the payload.
#
# Covers:
# - The same `404 invalid_user_code` body for every unknown-shape failure:
#   an unknown code, a dash-form code, and a used (redeemed) code. No
#   disclosure of which check failed.
# - The failed-lookup rate limit: 10 failures pass, the 11th answers 429
#   with Retry-After — and a successful lookup never burns budget.
# - Session required (401 without one); CSRF required on approve/deny (403).
# - The requester_ip / requester_ua fields ride the lookup payload.
#
# The Kemal chain runs fully via `call_api`, with the AuthHandler enabled —
# the same harness `oauth_flow_spec.cr` uses.

# Creates the `facet-cli` app — the one slug `Device.ALLOWED_SLUGS` admits.
private def create_cli_app(db) : {String, String}
  content = {
    slug:            "facet-cli",
    name:            "Facet CLI",
    description:     "The first-party command line client.",
    client_type:     "public",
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

# Seeds the facet-cli app, one usable role, an account holding it, and a
# logged-in session. Returns the app row id and client_id too, so tests
# can issue device records bound to the real app.
private def seed_cli_world(db, email = "clilookup@example.com", password = "cli-password")
  app_id, client_id = create_cli_app(db)
  create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
  account_id = create_test_account(db,
    email: email, password: password,
    roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
  session = login_token(email, password)
  {account_id: account_id, session: session, app_id: app_id, client_id: client_id}
end

# Clears the device-store Redis keys. `redis_cleanup` does not know the
# device prefixes; each device spec cleans its own keyspace (the duplicate
# definition shadows the one in the other spec files, same bodies).
def cleanup_device_redis : Nil
  prefixes = ["oauth_device:", "oauth_user_code:", "oauth_lookup_rl:"]
  with_redis do |r|
    prefixes.each do |prefix|
      r.scan_each(match: "#{prefix}*") { |key| r.del(key) }
    end
  end
end

# POST /OAuth/device/lookup with the session's bearer token.
private def device_lookup(session : String, user_code : String) : HTTP::Client::Response
  headers = bearer_headers(session)
  headers["Content-Type"] = "application/json"
  call_api(HTTP::Request.new("POST", "/OAuth/device/lookup",
    headers: headers, body: %({"user_code": #{user_code.to_json}})))
end

describe "OAuth — device lookup" do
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

  it "answers the same 404 body for an unknown, dash-form, and used code" do
    with_db do |db|
      world = seed_cli_world(db)

      unknown = device_lookup(world[:session], "KMXWQRST")
      assert_http_status(unknown, 404)

      dash_form = device_lookup(world[:session], "KMXW-QRST")
      assert_http_status(dash_form, 404)

      # A used code: issued, approved, redeemed at the store level. The
      # redeem removed the index, so the lookup misses like any unknown.
      issued = Facet::OAuth::DeviceStore.issue(
        client_id: "client_ABC", app_id: "app_01", requester_ip: nil, requester_ua: nil)
      normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)
      Facet::OAuth::DeviceStore.approve(normalized, world[:account_id], "iam.Roles.reader").should be_true
      Facet::OAuth::DeviceStore.redeem(issued.device_code).should_not be_nil
      used = device_lookup(world[:session], issued.user_code)
      assert_http_status(used, 404)

      # One body for every failure shape — no disclosure of the cause.
      unknown.body.should eq(dash_form.body)
      dash_form.body.should eq(used.body)
    end
  end

  it "rate-limits failed lookups and never counts a successful one" do
    with_db do |db|
      world = seed_cli_world(db)

      # The cap is 10 failures per window: ten 404s pass, the 11th trips.
      Facet::OAuth::Device::LOOKUP_RATE_LIMIT_CAP.times do
        failed = device_lookup(world[:session], "KMXWQRST")
        assert_http_status(failed, 404)
      end

      throttled = device_lookup(world[:session], "KMXWQRST")
      assert_http_status(throttled, 429)
      JSON.parse(throttled.body)["error"].as_s.should eq("slow_down")
      throttled.headers["Retry-After"]?.should_not be_nil

      # A live code still resolves after the cap: the counter runs on the
      # 404 path only, so a successful lookup never burns budget.
      issued = Facet::OAuth::DeviceStore.issue(
        client_id: world[:client_id], app_id: world[:app_id],
        requester_ip: "203.0.113.7", requester_ua: "facet-cli/2.0")
      success = device_lookup(world[:session], issued.user_code)
      assert_http_status(success, 200)
      payload = JSON.parse(success.body)
      payload["app"]["slug"].as_s.should eq("facet-cli")
    end
  end

  it "carries the requester fields and the expiry on the payload" do
    with_db do |db|
      world = seed_cli_world(db)
      issued = Facet::OAuth::DeviceStore.issue(
        client_id: world[:client_id], app_id: world[:app_id],
        requester_ip: "203.0.113.7", requester_ua: "facet-cli/2.0")

      resp = device_lookup(world[:session], issued.user_code)
      assert_http_status(resp, 200)
      payload = JSON.parse(resp.body)
      payload["requester_ip"].as_s.should eq("203.0.113.7")
      payload["requester_ua"].as_s.should eq("facet-cli/2.0")
      payload["expires_at"].as_s.should_not be_empty
      payload["state"].raw.should be_nil
      payload["requested_scope"].raw.should be_nil
    end
  end

  it "answers 401 without a session" do
    with_db do |db|
      seed_cli_world(db)
      no_auth_headers = HTTP::Headers{"Content-Type" => "application/json"}

      lookup = call_api(HTTP::Request.new("POST", "/OAuth/device/lookup",
        headers: no_auth_headers, body: %({"user_code": "BCDF-GHJK"})))
      assert_http_status(lookup, 401)
      JSON.parse(lookup.body)["error"].as_s.should eq("Authentication required")
    end
  end

  it "requires CSRF on approve and deny when the session rides the cookie" do
    with_db do |db|
      world = seed_cli_world(db)
      cookie_headers = HTTP::Headers{
        "Content-Type" => "application/json",
        "Cookie"       => "auth_token=#{world[:session]}",
      }

      approve = call_api_raw(HTTP::Request.new("POST", "/OAuth/device/approve",
        headers: cookie_headers,
        body: %({"user_code": "BCDF-GHJK", "role": "iam.Roles.reader"})))
      assert_http_status(approve, 403)

      deny = call_api_raw(HTTP::Request.new("POST", "/OAuth/device/deny",
        headers: cookie_headers, body: %({"user_code": "BCDF-GHJK"})))
      assert_http_status(deny, 403)
    end
  end
end
