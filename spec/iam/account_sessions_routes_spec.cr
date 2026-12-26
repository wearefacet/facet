# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"

HTTPTest.init

# Route-level specs for the operator session-administration endpoints:
#
# - GET    /Api/iam/accounts/:id/sessions
# - DELETE /Api/iam/accounts/:id/sessions/:session_id
# - DELETE /Api/iam/accounts/:id/sessions
#
# The gate chain mirrors the other operator account routes: AuthHandler
# session + CSRF header (on the DELETEs) + `manage_sessions` on
# `iam.Account` with the system bypass rejected, plus the target-account
# authority ceiling.

describe "IAM operator session routes", tags: ["db", "redis"] do
  around_each { |example| with_http_auth_handler(example) }

  before_each do
    with_db { |db| seed_iam_doctypes(db) }
  end

  it "GET /accounts/:id/sessions lists the target account's sessions" do
    with_db do |db|
      create_test_account(db, email: "operator@example.com", password: "pw-pw-pw")
      target_id = create_test_account(db, email: "target@example.com", password: "pw-pw-pw")

      # A login for the target creates one browser session.
      login_token("target@example.com", "pw-pw-pw")

      token = login_token("operator@example.com", "pw-pw-pw")
      resp = call_api(HTTP::Request.new("GET", "/Api/iam/accounts/#{target_id}/sessions",
        headers: bearer_headers(token)))
      assert_http_status(resp, 200)

      sessions = JSON.parse(resp.body)["sessions"].as_a
      sessions.size.should eq(1)
      sessions[0]["role"].as_s.should eq("iam.Roles.admin")
      sessions[0]["session_id"].as_s.should_not be_empty
    end
  end

  it "GET /accounts/:id/sessions is 403 for a role without manage_sessions" do
    with_db do |db|
      create_test_account(db, email: "viewer@example.com", password: "pw-pw-pw",
        roles: ["iam.Roles.viewer"], default_role: "iam.Roles.viewer")
      target_id = create_test_account(db, email: "target@example.com")

      token = login_token("viewer@example.com", "pw-pw-pw")
      resp = call_api(HTTP::Request.new("GET", "/Api/iam/accounts/#{target_id}/sessions",
        headers: bearer_headers(token)))
      assert_http_status(resp, 403)
    end
  end

  it "DELETE /accounts/:id/sessions/:session_id revokes one session" do
    with_db do |db|
      create_test_account(db, email: "operator@example.com", password: "pw-pw-pw")
      target_id = create_test_account(db, email: "target@example.com", password: "pw-pw-pw")
      login_token("target@example.com", "pw-pw-pw")

      sid = Facet::IAM::RedisSession.list_account_sessions(target_id).first

      token = login_token("operator@example.com", "pw-pw-pw")
      headers = bearer_headers(token)
      headers["X-Requested-With"] = "XMLHttpRequest"
      resp = call_api(HTTP::Request.new("DELETE",
        "/Api/iam/accounts/#{target_id}/sessions/#{sid}", headers: headers))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["revoked"].as_bool.should be_true

      Facet::IAM::RedisSession.load(sid).should be_nil
      Facet::IAM::RedisSession.list_account_sessions(target_id).should be_empty
    end
  end

  it "DELETE /accounts/:id/sessions/:session_id is idempotent for an unknown id" do
    with_db do |db|
      create_test_account(db, email: "operator@example.com", password: "pw-pw-pw")
      target_id = create_test_account(db, email: "target@example.com")

      token = login_token("operator@example.com", "pw-pw-pw")
      headers = bearer_headers(token)
      headers["X-Requested-With"] = "XMLHttpRequest"
      resp = call_api(HTTP::Request.new("DELETE",
        "/Api/iam/accounts/#{target_id}/sessions/does-not-exist", headers: headers))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["revoked"].as_bool.should be_false
    end
  end

  it "DELETE /accounts/:id/sessions/:session_id answers 404 for another account's session" do
    with_db do |db|
      create_test_account(db, email: "operator@example.com", password: "pw-pw-pw")
      account_a = create_test_account(db, email: "a@example.com", password: "pw-pw-pw")
      account_b = create_test_account(db, email: "b@example.com", password: "pw-pw-pw")
      login_token("a@example.com", "pw-pw-pw")
      sid_a = Facet::IAM::RedisSession.list_account_sessions(account_a).first

      token = login_token("operator@example.com", "pw-pw-pw")
      headers = bearer_headers(token)
      headers["X-Requested-With"] = "XMLHttpRequest"
      # The session belongs to account A, but the path names account B.
      resp = call_api(HTTP::Request.new("DELETE",
        "/Api/iam/accounts/#{account_b}/sessions/#{sid_a}", headers: headers))
      assert_http_status(resp, 404)
      Facet::IAM::RedisSession.load(sid_a).should_not be_nil
    end
  end

  it "DELETE /accounts/:id/sessions revokes every session of the target" do
    with_db do |db|
      create_test_account(db, email: "operator@example.com", password: "pw-pw-pw")
      target_id = create_test_account(db, email: "target@example.com", password: "pw-pw-pw")
      login_token("target@example.com", "pw-pw-pw")
      login_token("target@example.com", "pw-pw-pw")
      Facet::IAM::RedisSession.list_account_sessions(target_id).size.should eq(2)

      token = login_token("operator@example.com", "pw-pw-pw")
      headers = bearer_headers(token)
      headers["X-Requested-With"] = "XMLHttpRequest"
      resp = call_api(HTTP::Request.new("DELETE",
        "/Api/iam/accounts/#{target_id}/sessions", headers: headers))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["revoked"].as_i.should eq(2)
      Facet::IAM::RedisSession.list_account_sessions(target_id).should be_empty
    end
  end

  it "bounds session routes by the target account's role ceiling" do
    with_db do |db|
      low_role = create_test_role(db, "sess_low",
        [oauth_perm("manage_sessions", "iam.Account")], 30)
      high_role = create_test_role(db, "sess_high", [oauth_perm("read", "*.*")], 80)
      peer_role = create_test_role(db, "sess_peer", [oauth_perm("read", "*.*")], 30)

      create_test_account(db, email: "sess-operator@example.com", password: "pw-pw-pw",
        roles: [low_role], default_role: low_role)
      high_target = create_test_account(db, email: "sess-high@example.com",
        roles: [high_role], default_role: high_role)
      peer_target = create_test_account(db, email: "sess-peer@example.com",
        roles: [peer_role], default_role: peer_role)

      token = login_token("sess-operator@example.com", "pw-pw-pw")
      headers = bearer_headers(token)
      headers["X-Requested-With"] = "XMLHttpRequest"

      # Above the caller level: refused on the read and the revoke.
      assert_http_status(call_api(HTTP::Request.new("GET",
        "/Api/iam/accounts/#{high_target}/sessions", headers: bearer_headers(token))), 403)
      assert_http_status(call_api(HTTP::Request.new("DELETE",
        "/Api/iam/accounts/#{high_target}/sessions", headers: headers)), 403)

      # At the caller level: allowed.
      assert_http_status(call_api(HTTP::Request.new("GET",
        "/Api/iam/accounts/#{peer_target}/sessions", headers: bearer_headers(token))), 200)
    end
  end
end
