# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

ENV["APP_ENV"] = "test"
ENV["DATABASE_URL"] ||= "postgres://postgres:postgres@localhost:5433/facet_test?sslmode=disable"

require "spec"
require "../../src/cron/process_cache_expiry_sweep"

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

private def with_process_cache_spec_ttl(seconds : Int32, &) : Nil
  original = Facet::Config.instance
  Facet::Config.instance = Facet::Config.new(
    artifact_grant_secret: original.artifact_grant_secret,
    event: original.event,
    domains: original.domains,
    secrets: original.secrets,
    database: original.database,
    cache: Facet::Config::CacheConfig.new(staleness_ttl_s: seconds),
  )
  yield
ensure
  Facet::Config.instance = original if original
end

describe Facet::Cron::ProcessCacheExpirySweep do
  before_each do
    reset_oidc_cache_spec
    Facet::Doctype::DefinitionStore.cache = Facet::Doctype::RequestDefinitionCache.new
    Facet::IAM::RoleStore.cache = Facet::IAM::RoleStore::PassThrough.new
  end

  after_each do
    reset_oidc_cache_spec
    Facet::Doctype::DefinitionStore.cache = Facet::Doctype::RequestDefinitionCache.new
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::IAM::RoleStore.cache = Facet::IAM::RoleStore::PassThrough.new
  end

  it "names the registration metadata and sweeps every process-cache family" do
    # names the parent registration id, schedule key, and default
    Facet::Cron::ProcessCacheExpirySweep::TASK_ID.should eq("cache.expiry_sweep")
    Facet::Cron::ProcessCacheExpirySweep::SCHEDULE_KEY.should eq("cache.expiry_sweep_cron")
    Facet::Cron::ProcessCacheExpirySweep::DEFAULT_CRON.should eq("* * * * *")

    # sweeps every process-cache family and runs the task entry point
    with_process_cache_spec_ttl(60) do
      now = Time.instant
      definitions = Facet::Doctype::ProcessDefinitionCache.new(clock: -> { now })
      roles = Facet::IAM::RoleStore::ProcessCache.new(clock: -> { now })
      Facet::Doctype::DefinitionStore.cache = definitions
      Facet::IAM::RoleStore.cache = roles
      definitions.fetch("spec.Ghost") { nil }
      roles.fetch("iam.Roles.Ghost") { nil }

      calls = Hash(String, Int32).new(0)
      Facet::IAM::OIDC::Discovery.configure(ttl: 5.seconds, clock: -> { now })
      install_oidc_cache_spec_fetcher(calls)
      issuer = "https://a.example.test"
      Facet::IAM::OIDC::Discovery.endpoints(issuer)
      Facet::IAM::OIDC::Discovery.keys(issuer, "#{issuer}/jwks")

      now += 61.seconds
      report = Facet::Cron::ProcessCacheExpirySweep.sweep
      report.definitions.should eq(1)
      report.roles.should eq(1)
      report.endpoints.should eq(1)
      report.keys.should eq(1)
      Facet::Cron::ProcessCacheExpirySweep.call.should be_nil
    end
  end
end
