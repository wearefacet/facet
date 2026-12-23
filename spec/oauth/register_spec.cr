# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../../src/oauth/client_store"
require "../support/http_helper"
require "../support/redis_helper"

HTTPTest.init

# `POST /OAuth/register` — RFC 7591 dynamic client registration for MCP
# clients (`OAuth::Register`). The MCP authorization spec requires clients
# to self-register before the PKCE authorize flow; discovery advertises the
# endpoint as `registration_endpoint`.
#
# Registration persists the client identity and its redirect_uris; the MCP
# authorize branch requires an exact redirect-URI match against that stored
# list. These specs pin the wire contract — the minted public-client identity,
# the metadata echo, durability, the RFC 7591 error codes, and the
# unauthenticated reachability (the exact `AuthHandler::PUBLIC_ROUTES` entry is
# guarded by the no-header requests below, with the handler enabled).

def post_register(body : String) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  call_api(HTTP::Request.new("POST", "/OAuth/register", headers: headers, body: body))
end

def valid_register_body : String
  {
    redirect_uris:              ["http://localhost:8765/callback"],
    client_name:                "opencode",
    client_uri:                 "https://opencode.ai",
    token_endpoint_auth_method: "none",
    grant_types:                ["authorization_code", "refresh_token"],
    response_types:             ["code"],
    software_id:                "mcp-client",
  }.to_json
end

# Re-establishes the group `around_each` and per-example contract between
# inlined scenarios.
private def reset_oauth_register_scenario! : Nil
  with_db do |db|
    db.exec("TRUNCATE oauth_clients")
    db.exec("TRUNCATE mutations, projections RESTART IDENTITY CASCADE")
  end
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
  redis_cleanup
end

describe "OAuth — register endpoint", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    Facet::HTTP::AuthHandler.enabled = true
    begin
      example.run
    ensure
      Facet::HTTP::AuthHandler.enabled = false
      redis_cleanup
    end
  end

  it "advertises, registers, persists and caps public clients with accepted redirect forms" do
    # advertises the registration endpoint in the AS metadata
    resp = call_api(HTTP::Request.new("GET", "/.well-known/oauth-authorization-server"))
    assert_http_status(resp, 200)

    body = JSON.parse(resp.body)
    body["registration_endpoint"].as_s.should eq(
      "#{Facet::OAuth::Discovery.issuer}/OAuth/register")

    reset_oauth_register_scenario!

    # registers a public client with no session (guards the PUBLIC_ROUTES entry)
    # No Authorization header, no cookie — the route itself is the authority.
    resp = post_register(valid_register_body)
    assert_http_status(resp, 201)

    body = JSON.parse(resp.body)
    body["client_id"].as_s.should match(/\A[A-Za-z0-9_-]{43}\z/)
    body["client_id_issued_at"].as_i.should be_close(Time.utc.to_unix, 10)
    body["redirect_uris"].as_a.map(&.as_s).should eq(["http://localhost:8765/callback"])
    body["token_endpoint_auth_method"].as_s.should eq("none")
    body["grant_types"].as_a.map(&.as_s).should eq(["authorization_code", "refresh_token"])
    body["response_types"].as_a.map(&.as_s).should eq(["code"])
    body["client_name"].as_s.should eq("opencode")
    body["client_secret"]?.should be_nil

    reset_oauth_register_scenario!

    # mints a distinct client_id per registration
    first = JSON.parse(post_register(valid_register_body).body)["client_id"].as_s
    second = JSON.parse(post_register(valid_register_body).body)["client_id"].as_s
    first.should_not eq(second)

    reset_oauth_register_scenario!

    # persists the client registration and its redirect URIs
    resp = post_register(valid_register_body)
    assert_http_status(resp, 201)
    client_id = JSON.parse(resp.body)["client_id"].as_s

    with_db do |db|
      client = Facet::OAuth::ClientStore.find(db, client_id)
      client.should_not be_nil
      stored = client.not_nil!
      stored.redirect_uris.should eq(["http://localhost:8765/callback"])
      stored.client_name.should eq("opencode")
    end

    reset_oauth_register_scenario!

    # caps the registry and evicts the oldest registration
    with_db do |db|
      max = Facet::OAuth::ClientStore::MAX_CLIENTS
      db.exec(
        "INSERT INTO oauth_clients (client_id, redirect_uris, client_name, issued_at) " \
        "SELECT 'seed_' || g, '[\"http://localhost:1/cb\"]'::jsonb, NULL, " \
        "now() - (g || ' seconds')::interval " \
        "FROM generate_series(1, $1::int) g",
        max,
      )

      metadata = Facet::OAuth::Register.call(db, JSON.parse(valid_register_body))

      count = db.query_one("SELECT count(*) FROM oauth_clients", as: Int64)
      count.should eq(max.to_i64)
      Facet::OAuth::ClientStore.find(db, "seed_1").should_not be_nil
      Facet::OAuth::ClientStore.find(db, "seed_#{max}").should be_nil
      Facet::OAuth::ClientStore.find(db, metadata.client_id).should_not be_nil
    end

    reset_oauth_register_scenario!

    # accepts an https redirect target and ignores unknown metadata members
    req_body = {
      redirect_uris: ["https://client.example.com/callback"],
      software_id:   "some-client",
      logo_uri:      "https://client.example.com/logo.png",
    }.to_json
    resp = post_register(req_body)
    assert_http_status(resp, 201)
    JSON.parse(resp.body)["redirect_uris"].as_a.map(&.as_s)
      .should eq(["https://client.example.com/callback"])

    reset_oauth_register_scenario!

    # accepts the wildcard-port loopback redirect form
    req_body = {redirect_uris: ["http://127.0.0.1:*/callback", "http://facet.localhost:*/callback"]}.to_json
    resp = post_register(req_body)
    assert_http_status(resp, 201)

    reset_oauth_register_scenario!

    # accepts http on loopback hosts, including *.localhost subdomains
    req_body = {
      redirect_uris: [
        "http://localhost:8765/cb",
        "http://facet.localhost:8765/cb",
        "http://127.0.0.1:8765/cb",
        "http://[::1]:8765/cb",
      ],
    }.to_json
    resp = post_register(req_body)
    assert_http_status(resp, 201)

    reset_oauth_register_scenario!

    # accepts a grant_types subset of the supported grants
    req_body = {
      redirect_uris: ["http://localhost:9000/cb"],
      grant_types:   ["authorization_code"],
    }.to_json
    resp = post_register(req_body)
    assert_http_status(resp, 201)
  end

  it "rejects invalid redirect URIs and client metadata" do
    # rejects an http redirect target on a non-loopback host
    resp = post_register({redirect_uris: ["http://client.example.com/cb", "http://public.example.com/cb"]}.to_json)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_redirect_uri")

    reset_oauth_register_scenario!

    # rejects a wildcard port on https
    resp = post_register({redirect_uris: ["https://client.example.com:*"]}.to_json)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_redirect_uri")

    reset_oauth_register_scenario!

    # rejects a malformed redirect entry
    body = {
      redirect_uris: [
        "https://client.example.com/cb?x=1",
        "https://client.example.com/cb#x",
        "https://user@client.example.com/cb",
      ],
    }.to_json
    resp = post_register(body)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_redirect_uri")

    reset_oauth_register_scenario!

    # rejects a missing redirect_uris member
    resp = post_register({client_name: "no redirects"}.to_json)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_client_metadata")

    reset_oauth_register_scenario!

    # rejects a non-array redirect_uris member
    resp = post_register({redirect_uris: "http://localhost:1/cb"}.to_json)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_client_metadata")

    reset_oauth_register_scenario!

    # rejects a confidential client auth method
    body = {
      redirect_uris:              ["http://localhost:1/cb"],
      token_endpoint_auth_method: "client_secret_basic",
    }.to_json
    resp = post_register(body)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_client_metadata")

    reset_oauth_register_scenario!

    # rejects an unsupported grant type
    body = {
      redirect_uris: ["http://localhost:1/cb"],
      grant_types:   ["client_credentials"],
    }.to_json
    resp = post_register(body)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_client_metadata")

    reset_oauth_register_scenario!

    # rejects an unsupported response type
    body = {
      redirect_uris:  ["http://localhost:1/cb"],
      response_types: ["token"],
    }.to_json
    resp = post_register(body)
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_client_metadata")

    reset_oauth_register_scenario!

    # rejects a non-JSON body
    headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}
    resp = call_api(HTTP::Request.new("POST", "/OAuth/register",
      headers: headers, body: "redirect_uris=http%3A%2F%2Flocalhost%3A1%2Fcb"))
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("invalid_client_metadata")
  end
end
