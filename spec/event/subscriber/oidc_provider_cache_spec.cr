# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

ENV["APP_ENV"] = "test"
ENV["DATABASE_URL"] ||= "postgres://postgres:postgres@localhost:5433/facet_test?sslmode=disable"

require "spec"
require "../../../src/iam/oidc/discovery"
require "../../../src/event/subscriber/oidc_provider_cache"
require "../../support/oidc_cache_helper"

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
    warm_oidc_cache(a)
    warm_oidc_cache(b)

    update = %({"i":"1","c":{"id":"provider-1"},"h":{"event":"updated"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", update)
    warm_oidc_cache(a)
    warm_oidc_cache(b)
    oidc_cache_spec_count(calls, "#{a}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{a}/jwks").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{b}/jwks").should eq(2)

    delete = %({"i":"2","c":{"id":"provider-1"},"h":{"event":"deleted"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", delete)
    warm_oidc_cache(a)
    warm_oidc_cache(b)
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
    warm_oidc_cache(a)
    warm_oidc_cache(b)

    message = %({"i":"1","c":{"issuer":"#{a}"},"h":{"event":"deleted"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", message)
    warm_oidc_cache(a)
    warm_oidc_cache(b)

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
    warm_oidc_cache(a)
    warm_oidc_cache(b)

    message = %({"i":"1","c":{"issuer":"#{a}"},"h":{"event":"updated"},"r":null})
    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", message)
    warm_oidc_cache(a)
    warm_oidc_cache(b)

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
    warm_oidc_cache(issuer)

    subscriber.handle_message("fanout:iam.OIDCProvider:provider-1", "{")
    warm_oidc_cache(issuer)

    oidc_cache_spec_count(calls, "#{issuer}/.well-known/openid-configuration").should eq(2)
    oidc_cache_spec_count(calls, "#{issuer}/jwks").should eq(2)
  end
end
