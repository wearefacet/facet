# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../support/oidc_helper"
require "../support/webhook_helper"

# Installs a DNS mapping for the destination gate. Unlisted hosts fall back
# to the real resolver so IP literals still resolve without DNS.
def install_oidc_destination_resolver(entries : Hash(String, Array(String))) : Nil
  Facet::Webhook::TargetCheck.resolver = ->(host : String) do
    if ips = entries[host]?
      ips.map { |ip| Socket::IPAddress.new(ip, 0) }
    else
      Facet::Webhook::TargetCheck.resolve_real(host)
    end
  end
end

def with_oidc_destination_resolver(entries : Hash(String, Array(String)), &) : Nil
  previous = Facet::Webhook::TargetCheck.resolver
  install_oidc_destination_resolver(entries)
  yield
ensure
  Facet::Webhook::TargetCheck.resolver = previous if previous
end

private def oidc_destination_discovery_body(
  authorization : String = OIDC_AUTHORIZE,
  token : String = OIDC_TOKEN,
  jwks_uri : String = OIDC_JWKS_URI,
) : String
  {
    "issuer"                 => OIDC_ISSUER,
    "authorization_endpoint" => authorization,
    "token_endpoint"         => token,
    "jwks_uri"               => jwks_uri,
  }.to_json
end

private def oidc_destination_jwks_body : String
  jwk = OIDC::JWK.new(
    kty: "RSA", kid: "k1", alg: nil, crv: nil,
    n: "AQAB", e: "AQAB", x: nil, y: nil,
  )
  jwks_body([jwk])
end

describe Facet::IAM::OIDC::Destination do
  before_each do
    OIDC::Discovery.reset!
    OIDC::Fetcher.reset!
  end

  after_each do
    OIDC::Fetcher.reset!
    OIDC::Discovery.reset!
  end

  it "rejects an http discovery issuer" do
    with_oidc_destination_resolver({"idp.example.test" => ["93.184.216.34"]}) do
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints("http://idp.example.test")
      end
      ex.code.should eq("discovery_failed")
      ex.message.not_nil!.should contain("https")
    end
  end

  it "rejects a discovery issuer that resolves to a private address" do
    with_oidc_destination_resolver({"idp.example.test" => ["10.1.2.3"]}) do
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
      ex.code.should eq("discovery_failed")
      ex.message.not_nil!.should contain("private")
    end
  end

  it "rejects a discovery issuer that resolves to loopback" do
    with_oidc_destination_resolver({"idp.example.test" => ["127.0.0.1"]}) do
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
      ex.code.should eq("discovery_failed")
      ex.message.not_nil!.should contain("loopback")
    end
  end

  it "rejects a discovery issuer that resolves to a mix of public and private addresses" do
    with_oidc_destination_resolver({"idp.example.test" => ["93.184.216.34", "10.1.2.3"]}) do
      expect_raises(OIDC::Error, /private/) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
    end
  end

  it "rejects an unresolved discovery issuer" do
    with_oidc_destination_resolver({} of String => Array(String)) do
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
      ex.message.not_nil!.should contain("does not resolve")
    end
  end

  it "rejects an http discovered token endpoint" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(token: "http://idp.example.test/token"),
      oidc_destination_jwks_body,
    )
    stub_oidc(stub)
    ex = expect_raises(OIDC::Error) do
      OIDC::Discovery.endpoints(OIDC_ISSUER)
    end
    ex.code.should eq("discovery_failed")
    ex.message.not_nil!.should contain("token endpoint")
    ex.message.not_nil!.should contain("https")
  end

  it "rejects an http discovered authorization endpoint" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(authorization: "http://idp.example.test/authorize"),
      oidc_destination_jwks_body,
    )
    stub_oidc(stub)
    ex = expect_raises(OIDC::Error) do
      OIDC::Discovery.endpoints(OIDC_ISSUER)
    end
    ex.code.should eq("discovery_failed")
    ex.message.not_nil!.should contain("authorization endpoint")
    ex.message.not_nil!.should contain("https")
  end

  it "rejects a discovered authorization endpoint that resolves to a private address" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(authorization: "https://internal.example.test/authorize"),
      oidc_destination_jwks_body,
    )
    with_oidc_destination_resolver({
      "idp.example.test"      => ["93.184.216.34"],
      "internal.example.test" => ["10.0.0.5"],
    }) do
      stub.install
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
      ex.message.not_nil!.should contain("authorization endpoint")
      ex.message.not_nil!.should contain("private")
    end
  end

  it "rejects an http discovered JWKS URI" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(jwks_uri: "http://idp.example.test/jwks"),
      oidc_destination_jwks_body,
    )
    stub_oidc(stub)
    ex = expect_raises(OIDC::Error) do
      OIDC::Discovery.endpoints(OIDC_ISSUER)
    end
    ex.message.not_nil!.should contain("JWKS URI")
    ex.message.not_nil!.should contain("https")
  end

  it "rejects a discovered token endpoint that resolves to a private address" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(token: "https://internal.example.test/token"),
      oidc_destination_jwks_body,
    )
    with_oidc_destination_resolver({
      "idp.example.test"      => ["93.184.216.34"],
      "internal.example.test" => ["10.0.0.5"],
    }) do
      stub.install
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
      ex.message.not_nil!.should contain("token endpoint")
      ex.message.not_nil!.should contain("private")
    end
  end

  it "rejects a discovered JWKS URI that resolves to loopback" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(jwks_uri: "https://loopback.example.test/jwks"),
      oidc_destination_jwks_body,
    )
    with_oidc_destination_resolver({
      "idp.example.test"      => ["93.184.216.34"],
      "loopback.example.test" => ["127.0.0.1"],
    }) do
      stub.install
      ex = expect_raises(OIDC::Error) do
        OIDC::Discovery.endpoints(OIDC_ISSUER)
      end
      ex.message.not_nil!.should contain("JWKS URI")
      ex.message.not_nil!.should contain("loopback")
    end
  end

  it "rejects a discovered JWKS URI that is a loopback literal" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(jwks_uri: "https://127.0.0.1/jwks"),
      oidc_destination_jwks_body,
    )
    stub_oidc(stub)
    ex = expect_raises(OIDC::Error) do
      OIDC::Discovery.endpoints(OIDC_ISSUER)
    end
    ex.message.not_nil!.should contain("JWKS URI")
    ex.message.not_nil!.should contain("loopback")
  end

  it "rejects Discovery.keys with an http or private JWKS URL" do
    with_oidc_destination_resolver({"internal.example.test" => ["10.0.0.5"]}) do
      http = expect_raises(OIDC::Error) do
        OIDC::Discovery.keys(OIDC_ISSUER, "http://idp.example.test/jwks")
      end
      http.message.not_nil!.should contain("JWKS")
      http.message.not_nil!.should contain("https")

      loopback = expect_raises(OIDC::Error) do
        OIDC::Discovery.keys(OIDC_ISSUER, "https://127.0.0.1/jwks")
      end
      loopback.message.not_nil!.should contain("JWKS")
      loopback.message.not_nil!.should contain("loopback")

      private_uri = expect_raises(OIDC::Error) do
        OIDC::Discovery.keys(OIDC_ISSUER, "https://internal.example.test/jwks")
      end
      private_uri.message.not_nil!.should contain("JWKS")
      private_uri.message.not_nil!.should contain("private")
    end
  end

  it "rejects Fetcher.call before invoking the injected transport for a denied destination" do
    calls = 0
    OIDC::Fetcher.impl = ->(_method : String, _url : String?, _headers : ::HTTP::Headers, _body : String?) do
      calls += 1
      {status: 200, body: "{}"}
    end

    with_oidc_destination_resolver({"private.example.test" => ["10.0.0.5"]}) do
      [
        "http://idp.example.test/token",
        "https://127.0.0.1/token",
        "https://private.example.test/token",
      ].each do |url|
        expect_raises(OIDC::Error) do
          OIDC::Fetcher.call("GET", url)
        end
      end
    end
    calls.should eq(0)
  end

  it "ignores the webhook allowlist for discovery, token, and JWKS destinations" do
    stub = OidcIdpStub.new(
      oidc_destination_discovery_body(
        token: "https://internal.example.test/token",
        jwks_uri: "https://internal.example.test/jwks",
      ),
      oidc_destination_jwks_body,
    )
    with_oidc_destination_resolver({
      "idp.example.test"      => [OIDC_TEST_PUBLIC_IP],
      "internal.example.test" => ["10.0.0.5"],
    }) do
      with_webhook_config_raw(["internal.example.test", "10.0.0.5/32"], Facet::Config::WebhookConfig.new) do
        stub.install
        ex = expect_raises(OIDC::Error) do
          OIDC::Discovery.endpoints(OIDC_ISSUER)
        end
        ex.message.not_nil!.should contain("token endpoint")
        ex.message.not_nil!.should contain("private")

        wrong = expect_raises(OIDC::Error) do
          OIDC::Discovery.keys(OIDC_ISSUER, "https://internal.example.test/jwks")
        end
        wrong.message.not_nil!.should contain("JWKS")
        wrong.message.not_nil!.should contain("private")
      end
    end
  end

  it "accepts a valid public HTTPS discovery and JWKS" do
    stub = OidcIdpStub.new(oidc_destination_discovery_body, oidc_destination_jwks_body)
    stub_oidc(stub)

    endpoints = OIDC::Discovery.endpoints(OIDC_ISSUER)
    endpoints.authorization.should eq(OIDC_AUTHORIZE)
    endpoints.token.should eq(OIDC_TOKEN)
    endpoints.jwks_uri.should eq(OIDC_JWKS_URI)

    keys = OIDC::Discovery.keys(OIDC_ISSUER, endpoints.jwks_uri)
    keys.has_key?("k1").should be_true
    stub.discovery_calls.should eq(1)
    stub.jwks_calls.should eq(1)
  end
end
