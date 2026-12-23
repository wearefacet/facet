# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Shared OIDC discovery cache fixtures. These specs run without the full
# spec_helper, so this file requires the small source subset they use.

require "json"
require "socket"
require "../../src/iam/oidc/discovery"
require "../../src/webhook/target_check"

# Installs a fake OIDC fetcher that serves a fixed discovery document and
# JWKS, counting requests per URL in `calls`.
def install_oidc_cache_spec_fetcher(calls : Hash(String, Int32)) : Nil
  Facet::Webhook::TargetCheck.resolver = ->(_host : String) do
    [Socket::IPAddress.new("93.184.216.34", 0)]
  end

  Facet::IAM::OIDC::Fetcher.impl = ->(_method : String, url : String?, _headers : ::HTTP::Headers, _body : String?) do
    address = url.as(String)
    calls[address] = calls.fetch(address, 0) + 1
    if address.ends_with?("/.well-known/openid-configuration")
      suffix = "/.well-known/openid-configuration"
      issuer = address[0, address.size - suffix.size]
      body = {
        "issuer"                 => issuer,
        "authorization_endpoint" => "#{issuer}/authorize",
        "token_endpoint"         => "#{issuer}/token",
        "jwks_uri"               => "#{issuer}/jwks",
      }.to_json
      {status: 200, body: body}
    elsif address.ends_with?("/jwks")
      body = {
        "keys" => [
          {"kty" => "RSA", "kid" => "k1", "n" => "AQAB", "e" => "AQAB"},
        ],
      }.to_json
      {status: 200, body: body}
    else
      {status: 404, body: ""}
    end
  end
end

# Restores the real OIDC fetcher and resolver.
def reset_oidc_cache_spec : Nil
  Facet::IAM::OIDC::Fetcher.reset!
  Facet::IAM::OIDC::Discovery.configure
  Facet::Webhook::TargetCheck.resolver = ->(host : String) do
    Facet::Webhook::TargetCheck.resolve_real(host)
  end
  nil
end

# Reads the fetch count for one URL.
def oidc_cache_spec_count(calls : Hash(String, Int32), address : String) : Int32
  calls.fetch(address, 0)
end

# Warms the OIDC discovery cache for `issuer`.
def warm_oidc_cache(issuer : String) : Nil
  Facet::IAM::OIDC::Discovery.endpoints(issuer)
  Facet::IAM::OIDC::Discovery.keys(issuer, "#{issuer}/jwks")
  nil
end
