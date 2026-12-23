# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/app/address"
require "../../src/app/hosting"
require "../../src/oauth/authorize"
require "../../src/oauth/origin_cache"
require "../support/app_helper"

# Temporarily installs an `app_hosting` config from a YAML document and
# restores the original config and caches afterwards.
private def with_app_hosting(yaml_text : String, &)
  original = Facet::Config.instance
  yaml = YAML.parse(yaml_text)
  app_hosting = Facet::App::Address.parse_config(yaml["app_hosting"]?)
  Facet::Config.instance = Facet::Config.new(
    host: original.host,
    base_url: original.base_url,
    artifact_base_url: original.artifact_base_url,
    artifact_grant_secret: original.artifact_grant_secret,
    secrets: original.secrets,
    cache: Facet::Config::CacheConfig.new(staleness_ttl_s: 0),
    app_hosting: app_hosting,
  )
  begin
    yield
  ensure
    Facet::Config.instance = original
    Facet::App::Hosting::HostCache.reset
    Facet::OAuth::OriginCache.reset
  end
end

describe "automatic app addresses (app_hosting.domains)", tags: "db" do
  before_each do
    with_db { |db| seed_app_doctypes(db) }
    Facet::App::Hosting::HostCache.reset
    Facet::OAuth::OriginCache.reset
  end

  it "derives the default host from the slug for an active deployable app" do
    original = Facet::Config.instance
    yaml = YAML.parse(%({"app_hosting": {"domains": ["https://*.apps.example.test"]}}))
    app_hosting = Facet::App::Address.parse_config(yaml["app_hosting"]?)
    Facet::Config.instance = Facet::Config.new(
      host: original.host,
      base_url: original.base_url,
      artifact_base_url: original.artifact_base_url,
      artifact_grant_secret: original.artifact_grant_secret,
      secrets: original.secrets,
      cache: Facet::Config::CacheConfig.new(staleness_ttl_s: 0),
      app_hosting: app_hosting,
    )
    begin
      app_id = with_db do |db|
        result = Facet::Document::Create.call(
          db, "app", "App",
          %({"slug": "medtech", "name": "Medtech", "status": "active"}),
          Facet::RBAC::AuthContext.system,
        )
        expect_create_success(result).projection.id
      end
      Facet::App::Hosting::HostCache.reset
      Facet::App::Hosting::HostCache.app_for_host("medtech.apps.example.test").should eq(app_id)
      Facet::App::Hosting::HostCache.app_for_host("other.apps.example.test").should be_nil
    ensure
      Facet::Config.instance = original
      Facet::App::Hosting::HostCache.reset
    end
  end

  it "reserves wildcard names for custom hosts unless listed as an exception" do
    original = Facet::Config.instance
    yaml = YAML.parse(<<-YAML
      app_hosting:
        domains:
          - url: "https://*.apps.example.test"
            exceptions:
              - "custom.apps.example.test"
      YAML
    )
    app_hosting = Facet::App::Address.parse_config(yaml["app_hosting"]?)
    Facet::Config.instance = Facet::Config.new(
      host: original.host,
      base_url: original.base_url,
      artifact_base_url: original.artifact_base_url,
      artifact_grant_secret: original.artifact_grant_secret,
      secrets: original.secrets,
      cache: Facet::Config::CacheConfig.new(staleness_ttl_s: 0),
      app_hosting: app_hosting,
    )
    begin
      with_db do |db|
        reserved = Facet::Document::Create.call(
          db, "app", "App",
          %({"slug": "reserved-#{unique_suffix}", "name": "Reserved", "status": "active", "host": "locked.apps.example.test"}),
          Facet::RBAC::AuthContext.system,
        )
        err = expect_create_error(reserved, 422)
        err.details.not_nil!.any?(&.message.includes?("apps wildcard")).should be_true

        allowed = Facet::Document::Create.call(
          db, "app", "App",
          %({"slug": "allowed-#{unique_suffix}", "name": "Allowed", "status": "active", "host": "custom.apps.example.test"}),
          Facet::RBAC::AuthContext.system,
        )
        expect_create_success(allowed)
      end
    ensure
      Facet::Config.instance = original
      Facet::App::Hosting::HostCache.reset
    end
  end

  it "allows CORS for the derived automatic origin" do
    with_app_hosting("app_hosting:\n  domains:\n    - \"https://*.apps.example.test\"\n") do
      with_db do |db|
        result = Facet::Document::Create.call(
          db, "app", "App",
          %({"slug": "medtech", "name": "Medtech", "status": "active"}),
          Facet::RBAC::AuthContext.system,
        )
        expect_create_success(result)
      end
      Facet::OAuth::OriginCache.reset
      Facet::OAuth::OriginCache.origin_allowed?("https://medtech.apps.example.test").should be_true
      Facet::OAuth::OriginCache.origin_allowed?("https://other.apps.example.test").should be_false
    end
  end

  it "accepts an automatic redirect callback path and exposes the automatic origin" do
    with_app_hosting("app_hosting:\n  domains:\n    - \"https://*.apps.example.test\"\n") do
      created = with_db do |db|
        result = Facet::Document::Create.call(
          db, "app", "App",
          %({"slug": "medtech", "name": "Medtech", "status": "active", "redirect_uris": ["https://custom.example.com/cb"], "allowed_origins": ["https://custom.example.com"]}),
          Facet::RBAC::AuthContext.system,
        )
        expect_create_success(result).projection
      end
      client_id = created.content["client_id"].as_s
      with_db do |db|
        params = Facet::OAuth::Authorize::Params.new(
          client_id: client_id,
          redirect_uri: "https://medtech.apps.example.test/oauth/callback",
          state: nil,
          code_challenge: "challenge",
          scope: nil,
        )
        app = Facet::OAuth::Authorize.load_app(db, params)
        app.redirect_uris.should contain("https://medtech.apps.example.test")
        app.redirect_uris.should contain("https://custom.example.com/cb")
        app.allowed_origins.should contain("https://medtech.apps.example.test")
        app.allowed_origins.should contain("https://custom.example.com")
      end
    end
  end

  it "gives a no_asset app no automatic address" do
    with_app_hosting("app_hosting:\n  domains:\n    - \"https://*.apps.example.test\"\n") do
      created = with_db do |db|
        result = Facet::Document::Create.call(
          db, "app", "App",
          %({"slug": "cli-tool", "name": "CLI Tool", "status": "active", "no_asset": true}),
          Facet::RBAC::AuthContext.system,
        )
        expect_create_success(result).projection
      end
      Facet::App::Hosting::HostCache.reset
      Facet::OAuth::OriginCache.reset
      Facet::App::Hosting::HostCache.app_for_host("cli-tool.apps.example.test").should be_nil
      Facet::OAuth::OriginCache.origin_allowed?("https://cli-tool.apps.example.test").should be_false

      client_id = created.content["client_id"].as_s
      with_db do |db|
        params = Facet::OAuth::Authorize::Params.new(
          client_id: client_id,
          redirect_uri: "https://cli-tool.apps.example.test/oauth/callback",
          state: nil,
          code_challenge: "challenge",
          scope: nil,
        )
        expect_raises(Facet::OAuth::Authorize::InvalidRequest) do
          Facet::OAuth::Authorize.load_app(db, params)
        end
      end
    end
  end

  it "drops an ambiguous host when wildcard templates overlap" do
    original = Facet::Config.instance
    yaml = YAML.parse(<<-YAML
      app_hosting:
        domains:
          - "https://*.example.test"
          - "https://*-app.example.test"
      YAML
    )
    app_hosting = Facet::App::Address.parse_config(yaml["app_hosting"]?)
    Facet::Config.instance = Facet::Config.new(
      host: original.host,
      base_url: original.base_url,
      artifact_base_url: original.artifact_base_url,
      artifact_grant_secret: original.artifact_grant_secret,
      secrets: original.secrets,
      cache: Facet::Config::CacheConfig.new(staleness_ttl_s: 0),
      app_hosting: app_hosting,
    )
    begin
      with_db do |db|
        ["foo", "foo-app"].each do |slug|
          result = Facet::Document::Create.call(
            db, "app", "App",
            %({"slug": "#{slug}", "name": "#{slug}", "status": "active"}),
            Facet::RBAC::AuthContext.system,
          )
          expect_create_success(result)
        end
      end
      Facet::App::Hosting::HostCache.reset
      # `foo-app.example.test` is produced by both `foo` (second template)
      # and `foo-app` (first template): fail closed.
      Facet::App::Hosting::HostCache.app_for_host("foo-app.example.test").should be_nil
      Facet::App::Hosting::HostCache.app_for_host("foo.example.test").should_not be_nil
    ensure
      Facet::Config.instance = original
      Facet::App::Hosting::HostCache.reset
    end
  end
end
