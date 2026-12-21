# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

ENV["APP_ENV"] = "test"
ENV["DATABASE_URL"] ||= "postgres://postgres:postgres@localhost:5433/facet_test?sslmode=disable"

require "spec"
require "../../../src/iam/oidc/discovery"
require "../../../src/event/subscriber/oidc_provider_cache"

private def install_oidc_cache_spec_fetcher(calls : Hash(String, Int32)) : Nil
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

private def reset_oidc_cache_spec : Nil
  Facet::IAM::OIDC::Fetcher.reset!
  Facet::IAM::OIDC::Discovery.configure
  Facet::Webhook::TargetCheck.resolver = ->(host : String) do
    Facet::Webhook::TargetCheck.resolve_real(host)
  end
  nil
end

private def oidc_cache_spec_count(calls : Hash(String, Int32), address : String) : Int32
  calls.fetch(address, 0)
end

private def warm_oidc_provider_cache_spec(issuer : String) : Nil
  Facet::IAM::OIDC::Discovery.endpoints(issuer)
  Facet::IAM::OIDC::Discovery.keys(issuer, "#{issuer}/jwks")
  nil
end

describe Facet::Event::Subscriber::OidcProviderCache do
  before_each do
    reset_oidc_cache_spec
  end

  after_each do
    reset_oidc_cache_spec
  end

  it "clears both discovery maps on standard update and delete events" do
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    subscriber = Facet::Event::Subscriber::OidcProviderCache.new("redis://localhost:6379/0", "spec")
    a = "https://a.example.test"
    b = "https://b.example.test"
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)

    update = %({"i":"1","c":{"id":"provider-1"},"h":{"event":"updated"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", update)
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)
    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(2)

    delete = %({"i":"2","c":{"id":"provider-1"},"h":{"event":"deleted"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", delete)
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)
    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(3)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(3)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(3)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(3)
  end

  it "uses per-issuer invalidation when a delete event supplies the issuer" do
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    subscriber = Facet::Event::Subscriber::OidcProviderCache.new("redis://localhost:6379/0", "spec")
    a = "https://a.example.test"
    b = "https://b.example.test"
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)

    message = %({"i":"1","c":{"issuer":"#{a}"},"h":{"event":"deleted"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", message)
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)

    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(1)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(1)
  end

  it "clears all issuers when an update does not name the previous issuer" do
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    subscriber = Facet::Event::Subscriber::OidcProviderCache.new("redis://localhost:6379/0", "spec")
    a = "https://a.example.test"
    b = "https://b.example.test"
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)

    message = %({"i":"1","c":{"issuer":"#{a}"},"h":{"event":"updated"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", message)
    warm_oidc_provider_cache_spec(a)
    warm_oidc_provider_cache_spec(b)

    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(2)
  end

  it "clears discovery entries when the event payload is malformed" do
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    subscriber = Facet::Event::Subscriber::OidcProviderCache.new("redis://localhost:6379/0", "spec")
    issuer = "https://a.example.test"
    warm_oidc_provider_cache_spec(issuer)

    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", "{")
    warm_oidc_provider_cache_spec(issuer)

    oidc_cache_spec_count(calls, "#{issuer}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{issuer}/jwks").should eq(2)
  end
end
