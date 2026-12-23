# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

ENV["APP_ENV"] = "test"
ENV["DATABASE_URL"] ||= "postgres://postgres:postgres@localhost:5433/facet_test?sslmode=disable"

require "spec"
require "../../src/iam/oidc/discovery"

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

private def warm_oidc_cache_spec(issuer : String) : Nil
  Facet::IAM::OIDC::Discovery.endpoints(issuer)
  Facet::IAM::OIDC::Discovery.keys(issuer, "#{issuer}/jwks")
  nil
end

describe Facet::IAM::OIDC::Discovery do
  before_each do
    reset_oidc_cache_spec
  end

  after_each do
    reset_oidc_cache_spec
  end

  it "uses and participates in the TTL and invalidation sweep cache" do
    # caches both entry types and performs one explicit forced refresh
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    issuer = "https://a.example.test"

    2.times { Facet::IAM::OIDC::Discovery.endpoints(issuer) }
    2.times { Facet::IAM::OIDC::Discovery.keys(issuer, "#{issuer}/jwks") }
    oidc_cache_spec_count(calls, "#{issuer}/.well-known/openid-configuration").should eq(1)
    oidc_cache_spec_count(calls, "#{issuer}/jwks").should eq(1)

    Facet::IAM::OIDC::Discovery.keys(issuer, "#{issuer}/jwks", refresh: true)
    oidc_cache_spec_count(calls, "#{issuer}/jwks").should eq(2)
    # evicts the least recently used endpoint issuer at the cap
    reset_oidc_cache_spec
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    Facet::IAM::OIDC::Discovery.configure(max_issuers: 2)
    a = "https://a.example.test"
    b = "https://b.example.test"
    c = "https://c.example.test"

    Facet::IAM::OIDC::Discovery.endpoints(a)
    Facet::IAM::OIDC::Discovery.endpoints(b)
    Facet::IAM::OIDC::Discovery.endpoints(a)
    Facet::IAM::OIDC::Discovery.endpoints(c)
    Facet::IAM::OIDC::Discovery.endpoints(a)
    Facet::IAM::OIDC::Discovery.endpoints(b)

    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(1)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{c}/.well-known/openid-configuration").should eq(1)
    # evicts the least recently used JWKS issuer at the cap
    reset_oidc_cache_spec
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    Facet::IAM::OIDC::Discovery.configure(max_issuers: 2)
    a = "https://a.example.test"
    b = "https://b.example.test"
    c = "https://c.example.test"

    Facet::IAM::OIDC::Discovery.keys(a, "#{a}/jwks")
    Facet::IAM::OIDC::Discovery.keys(b, "#{b}/jwks")
    Facet::IAM::OIDC::Discovery.keys(a, "#{a}/jwks")
    Facet::IAM::OIDC::Discovery.keys(c, "#{c}/jwks")
    Facet::IAM::OIDC::Discovery.keys(a, "#{a}/jwks")
    Facet::IAM::OIDC::Discovery.keys(b, "#{b}/jwks")

    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(1)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(2)
    oidc_cache_spec_count(calls, "#{c}/jwks").should eq(1)
    # sweeps untouched endpoint and JWKS entries after expiry
    reset_oidc_cache_spec
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    now = Time.instant
    Facet::IAM::OIDC::Discovery.configure(ttl: 5.seconds, clock: -> { now })
    issuer = "https://a.example.test"
    warm_oidc_cache_spec(issuer)

    now += 6.seconds
    report = Facet::IAM::OIDC::Discovery.sweep_expired
    report[:endpoints].should eq(1)
    report[:keys].should eq(1)

    warm_oidc_cache_spec(issuer)
    oidc_cache_spec_count(calls, "#{issuer}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{issuer}/jwks").should eq(2)
    # invalidates one issuer or all issuers in both maps
    reset_oidc_cache_spec
    calls = Hash(String, Int32).new(0)
    install_oidc_cache_spec_fetcher(calls)
    a = "https://a.example.test"
    b = "https://b.example.test"
    warm_oidc_cache_spec(a)
    warm_oidc_cache_spec(b)

    Facet::IAM::OIDC::Discovery.invalidate(a)
    warm_oidc_cache_spec(a)
    warm_oidc_cache_spec(b)
    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(1)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(1)

    Facet::IAM::OIDC::Discovery.invalidate
    warm_oidc_cache_spec(a)
    warm_oidc_cache_spec(b)
    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(3)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(3)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(2)
    # rejects invalid cache bounds
    reset_oidc_cache_spec
    expect_raises(ArgumentError, "max_issuers") do
      Facet::IAM::OIDC::Discovery.configure(max_issuers: 0)
    end
    expect_raises(ArgumentError, "ttl") do
      Facet::IAM::OIDC::Discovery.configure(ttl: Time::Span.zero)
    end
    # does not reinsert an in-flight fetch after invalidation
    reset_oidc_cache_spec
    call_count = 0
    started = Channel(Nil).new
    release = Channel(Nil).new
    done = Channel(String).new
    issuer = "https://a.example.test"

    Facet::Webhook::TargetCheck.resolver = ->(_host : String) do
      [Socket::IPAddress.new("93.184.216.34", 0)]
    end
    Facet::IAM::OIDC::Fetcher.impl = ->(_method : String, _url : String?, _headers : ::HTTP::Headers, _body : String?) do
      call_count += 1
      if call_count == 1
        started.send(nil)
        release.receive
      end
      body = {
        "issuer"                 => issuer,
        "authorization_endpoint" => "#{issuer}/authorize",
        "token_endpoint"         => "#{issuer}/token",
        "jwks_uri"               => "#{issuer}/jwks",
      }.to_json
      {status: 200, body: body}
    end

    spawn(name: "oidc-cache-in-flight") do
      begin
        Facet::IAM::OIDC::Discovery.endpoints(issuer)
        done.send("ok")
      rescue ex : Exception
        done.send("#{ex.class}: #{ex.message}")
      end
    end

    started.receive
    Facet::IAM::OIDC::Discovery.invalidate
    release.send(nil)
    done.receive.should eq("ok")

    Facet::IAM::OIDC::Discovery.endpoints(issuer)
    call_count.should eq(2)
  end
end
