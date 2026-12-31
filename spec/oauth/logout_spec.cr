# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/oauth_helper"

HTTPTest.init

# RP-Initiated Logout and consent account disclosure.
#
# Covers:
# - GET /OAuth/logout ends the browser session named by the token, clears the
#   session cookies, and redirects to a registered post_logout_redirect_uri
#   with the opaque `state` appended.
# - An unregistered return address, unknown client, or missing client_id is
#   refused with an OAuth error and never redirects; the session stays live.
# - A signed-out visitor gets an idempotent redirect and cookie clear.
# - The consent payload names the signed-in account (email + display name).

describe "OAuth — RP-Initiated Logout", tags: ["db", "redis"] do
  around_each { |example| with_oauth_http_auth_handler(example) }

  before_each_seed_app_iam

  it "ends the browser session, clears cookies, and redirects to the registered return address" do
    with_db do |db|
      _, client_id = create_test_app(db, "logout-app",
        redirect_uris: ["https://app.example.com/after-logout"])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db,
        email: "logout@example.com",
        password: "logout-password",
        roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
      session = login_token("logout@example.com", "logout-password")
      sid = Facet::IAM::JWT.decode(session, Facet::IAM::TokenEmitter.keys)
        .payload["sid"].as_s
      Facet::IAM::RedisSession.load(sid).should_not be_nil

      query = URI::Params.encode({
        "client_id"                => client_id,
        "post_logout_redirect_uri" => "https://app.example.com/after-logout",
        "state"                    => "bye state",
      })
      resp = call_api(HTTP::Request.new("GET", "/OAuth/logout?#{query}",
        headers: bearer_headers(session)))
      assert_http_status(resp, 302)

      location = resp.headers["Location"]?
      location.should eq("https://app.example.com/after-logout?state=bye+state")

      cookies = resp.headers.get?("Set-Cookie").try(&.join("\n")) || ""
      cookies.should contain("auth_token=")
      cookies.should contain("refresh_token=")

      Facet::IAM::RedisSession.load(sid).should be_nil

      with_db do |event_db|
        event = event_db.query_one?(
          "SELECT content->>'event' FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
          "AND content->>'account_id' = $1 AND content->>'event' = 'logout' ORDER BY created_at DESC LIMIT 1",
          account_id, as: String?)
        event.should eq("logout")
      end
    end
  end

  it "refuses an unregistered return address, an unknown client, and a missing client_id" do
    with_db do |db|
      _, client_id = create_test_app(db, "logout-guard-app",
        redirect_uris: ["https://app.example.com/after-logout"])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      create_test_account(db,
        email: "logoutguard@example.com",
        password: "logout-guard-password",
        roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
      session = login_token("logoutguard@example.com", "logout-guard-password")
      sid = Facet::IAM::JWT.decode(session, Facet::IAM::TokenEmitter.keys)
        .payload["sid"].as_s

      # An unregistered return address never becomes a redirect target.
      query = URI::Params.encode({
        "client_id"                => client_id,
        "post_logout_redirect_uri" => "https://evil.example/steal",
      })
      resp = call_api(HTTP::Request.new("GET", "/OAuth/logout?#{query}",
        headers: bearer_headers(session)))
      assert_http_status(resp, 400)
      resp.headers["Location"]?.should be_nil
      JSON.parse(resp.body)["error"].as_s.should eq("invalid_request")
      Facet::IAM::RedisSession.load(sid).should_not be_nil

      # An unknown client_id.
      query = URI::Params.encode({
        "client_id"                => "no-such-client",
        "post_logout_redirect_uri" => "https://app.example.com/after-logout",
      })
      resp = call_api(HTTP::Request.new("GET", "/OAuth/logout?#{query}",
        headers: bearer_headers(session)))
      assert_http_status(resp, 400)
      resp.headers["Location"]?.should be_nil
      JSON.parse(resp.body)["error"].as_s.should eq("invalid_client")

      # A return address with no client_id.
      query = URI::Params.encode({
        "post_logout_redirect_uri" => "https://app.example.com/after-logout",
      })
      resp = call_api(HTTP::Request.new("GET", "/OAuth/logout?#{query}",
        headers: bearer_headers(session)))
      assert_http_status(resp, 400)
      resp.headers["Location"]?.should be_nil
      JSON.parse(resp.body)["error"].as_s.should eq("invalid_request")
      Facet::IAM::RedisSession.load(sid).should_not be_nil
    end
  end

  it "is idempotent with no session and falls back to the local login page" do
    with_db do |db|
      _, client_id = create_test_app(db, "logout-idempotent-app",
        redirect_uris: ["https://app.example.com/after-logout"])
      query = URI::Params.encode({
        "client_id"                => client_id,
        "post_logout_redirect_uri" => "https://app.example.com/after-logout",
      })
      resp = call_api(HTTP::Request.new("GET", "/OAuth/logout?#{query}"))
      assert_http_status(resp, 302)
      resp.headers["Location"]?.should eq("https://app.example.com/after-logout")
      cookies = resp.headers.get?("Set-Cookie").try(&.join("\n")) || ""
      cookies.should contain("auth_token=")
      cookies.should contain("refresh_token=")

      no_target = call_api(HTTP::Request.new("GET", "/OAuth/logout"))
      assert_http_status(no_target, 302)
      no_target.headers["Location"]?.should eq("/Login")
    end
  end

  it "names the signed-in account on the consent payload" do
    with_db do |db|
      _, client_id = create_test_app(db, "account-consent-app",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      create_test_role(db, "reader", [oauth_perm("read", "crm.Contact")])
      account_id = create_test_account(db,
        email: "consent-account@example.com",
        display_name: "Consent Account",
        password: "consent-password",
        roles: ["iam.Roles.reader"], default_role: "iam.Roles.reader")
      session = login_token("consent-account@example.com", "consent-password")

      query = URI::Params.encode({
        "response_type"         => "code",
        "client_id"             => client_id,
        "redirect_uri"          => "https://app.example.com/cb",
        "code_challenge"        => s256_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
        "code_challenge_method" => "S256",
      })
      resp = call_api(HTTP::Request.new("GET", "/OAuth/authorize?#{query}",
        headers: bearer_headers(session)))
      assert_http_status(resp, 200)
      account = JSON.parse(resp.body)["account"]
      account["id"].as_s.should eq(account_id)
      account["email"].as_s.should eq("consent-account@example.com")
      account["display_name"].as_s.should eq("Consent Account")
    end
  end
end
