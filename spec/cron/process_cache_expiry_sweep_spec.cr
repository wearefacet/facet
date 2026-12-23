# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

ENV["APP_ENV"] = "test"
ENV["DATABASE_URL"] ||= "postgres://postgres:postgres@localhost:5433/facet_test?sslmode=disable"

require "spec"
require "../../src/cron/process_cache_expiry_sweep"
require "../support/oidc_cache_helper"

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
