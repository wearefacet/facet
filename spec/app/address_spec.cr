# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/app/address"

describe Facet::App::Address do
  describe ".valid_slug?" do
    it "accepts a DNS-safe single label and rejects labels DNS cannot use" do
      # accepts a DNS-safe single label
      ["a", "medtech", "crm-portal", "app2", "a-b-c"].each do |slug|
        Facet::App::Address.valid_slug?(slug).should be_true
      end

      # rejects labels DNS cannot use
      ["", "-bad", "bad-", "bad_slug", "Bad", "a.b", "a" * 64].each do |slug|
        Facet::App::Address.valid_slug?(slug).should be_false
      end
    end
  end

  describe ".parse_config" do
    it "parses templates, keeps scheme and port, rejects invalid ones and encodes the payload" do
      # parses wildcard URL templates and optional exceptions
      yaml = YAML.parse(<<-YAML
        app_hosting:
          domains:
            - "https://*.app-facet.domains.tld"
            - url: "https://*-app.example.tld"
              exceptions:
                - "custom-app.example.tld"
        YAML
      )
      config = Facet::App::Address.parse_config(yaml["app_hosting"]?)
      config.enabled?.should be_true
      config.hosts_for("medtech").should eq(
        ["medtech.app-facet.domains.tld", "medtech-app.example.tld"]
      )
      config.origins_for("medtech").should eq(
        ["https://medtech.app-facet.domains.tld", "https://medtech-app.example.tld"]
      )
      config.matches_template?("custom-app.example.tld").should be_true
      config.exception?("custom-app.example.tld").should be_true
      config.custom_host_reserved?("custom-app.example.tld").should be_false
      config.custom_host_reserved?("other-app.example.tld").should be_true

      # keeps the scheme and port in the derived origin
      yaml = YAML.parse(<<-YAML
        app_hosting:
          domains:
            - "https://*.apps.localhost:3443"
        YAML
      )
      config = Facet::App::Address.parse_config(yaml["app_hosting"]?)
      config.origins_for("medtech").should eq(["https://medtech.apps.localhost:3443"])

      # rejects invalid templates
      [
        "https://app-facet.domains.tld",
        "https://*.*.domains.tld",
        "https://example.*",
        "https://*.domains.tld/path",
        "http://*.domains.tld",
        "https://*.domains.tld:99999",
      ].each do |url|
        yaml = YAML.parse("app_hosting:\n  domains:\n    - \"#{url}\"\n")
        expect_raises(ArgumentError) do
          Facet::App::Address.parse_config(yaml["app_hosting"]?)
        end
      end

      # validates exceptions against their template
      yaml = YAML.parse(<<-YAML
        app_hosting:
          domains:
            - url: "https://*.example.tld"
              exceptions:
                - "other.example.org"
        YAML
      )
      expect_raises(ArgumentError, /does not match/) do
        Facet::App::Address.parse_config(yaml["app_hosting"]?)
      end

      # encodes the templates for the session payload
      yaml = YAML.parse(<<-YAML
        app_hosting:
          domains:
            - url: "https://*.example.tld"
              exceptions:
                - "custom.example.tld"
        YAML
      )
      encoded = Facet::App::Address.parse_config(yaml["app_hosting"]?).to_json_value
      encoded.as_a.first.as_h.should eq({
        "scheme"       => JSON::Any.new("https"),
        "host_pattern" => JSON::Any.new("*.example.tld"),
        "port"         => JSON::Any.new(nil),
        "exceptions"   => JSON::Any.new([JSON::Any.new("custom.example.tld")]),
      })
    end
  end
end
