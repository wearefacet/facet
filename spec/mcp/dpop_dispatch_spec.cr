# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../../src/oauth/dpop"
require "../../src/mcp/dispatch"
require "../../src/mcp"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/oauth_helper"

HTTPTest.init

# DPoP sender-constraint on the MCP resource server.
#
# A `cnf`-bound MCP access token must ride under the `DPoP` authorization
# scheme with a fresh, matching proof (`htm`, `htu`, `ath`). A missing,
# wrong-key, or replayed proof answers 401. An unbound MCP token stays a
# plain Bearer credential.
private def mcp_dpop_token(account_id : String, role : String, jkt : String? = nil) : String
  payload, _exp = Facet::IAM::JWT.build_access_payload(
    account_id: account_id,
    session_id: Random::Secure.hex(16),
    role: role,
    aud: Facet::MCP.resource_identifier(role),
    cnf_jkt: jkt,
  )
  Facet::IAM::JWT.sign(payload, Facet::IAM::TokenEmitter.signing_key, Facet::IAM::TokenEmitter.kid)
end

private def mcp_dpop_request(
  role_slug : String,
  token : String,
  scheme : String,
  proof : String? = nil,
) : HTTP::Client::Response
  headers = HTTP::Headers{
    "Authorization" => "#{scheme} #{token}",
    "Content-Type"  => "application/json",
  }
  headers["DPoP"] = proof if proof
  body = %({"jsonrpc":"2.0","id":1,"method":"ping"})
  call_api(HTTP::Request.new("POST", "#{Facet::MCP::PATH_PREFIX}/#{role_slug}",
    headers: headers, body: body))
end

describe "MCP DPoP sender-constraint", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    begin
      example.run
    ensure
      redis_cleanup
    end
  end

  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
      create_test_role(db, "editor", [oauth_perm("read", "*.*")])
    end
  end

  it "requires a matching fresh proof for a cnf-bound token and keeps unbound tokens bearer" do
    with_db do |db|
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      role_slug = "iam.Roles.editor"
      path = "#{Facet::MCP::PATH_PREFIX}/#{role_slug}"
      htu = Facet::OAuth::HTU.reconstruct(path)

      pair = dpop_key_pair
      token = mcp_dpop_token(account_id, role_slug, pair.jkt)
      ath = Facet::OAuth::DPoP.compute_ath(token)

      # Bearer presentation of a bound token fails closed.
      assert_http_status(mcp_dpop_request(role_slug, token, "Bearer"), 401)

      # The DPoP scheme without a proof fails.
      assert_http_status(mcp_dpop_request(role_slug, token, "DPoP"), 401)

      # A proof signed by another key fails the thumbprint comparison.
      wrong_proof = sign_dpop_proof(dpop_key_pair, htm: "POST", htu: htu, ath: ath)
      assert_http_status(mcp_dpop_request(role_slug, token, "DPoP", wrong_proof), 401)

      # A valid proof dispatches.
      proof = sign_dpop_proof(pair, htm: "POST", htu: htu, ath: ath)
      ok = mcp_dpop_request(role_slug, token, "DPoP", proof)
      assert_http_status(ok, 200)
      JSON.parse(ok.body)["result"].as_h.should be_empty

      # Replaying the same jti fails.
      assert_http_status(mcp_dpop_request(role_slug, token, "DPoP", proof), 401)

      # An unbound MCP token still works as a plain Bearer credential.
      unbound = mcp_dpop_token(account_id, role_slug)
      assert_http_status(mcp_dpop_request(role_slug, unbound, "Bearer"), 200)

      # The reverse mismatch fails: unbound token under the DPoP scheme.
      unbound_ath = Facet::OAuth::DPoP.compute_ath(unbound)
      unbound_proof = sign_dpop_proof(pair, htm: "POST", htu: htu, ath: unbound_ath)
      assert_http_status(mcp_dpop_request(role_slug, unbound, "DPoP", unbound_proof), 401)
    end
  end
end
