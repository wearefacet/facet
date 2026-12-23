# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "yaml"
require "../../src/app/address"
require "../../src/app/origin_policy"

private def origin_hosting_config(yaml : String) : Facet::App::Address::Config
  parsed = YAML.parse(yaml)
  Facet::App::Address.parse_config(parsed["app_hosting"]?)
end

describe Facet::App::OriginPolicy do
  empty_hosting = Facet::App::Address::Config.new

  describe ".owned?" do
    it "evaluates host, port, redirect, loopback, automatic-origin, and shape rules" do
      # owns an https origin on the custom host with no port
      Facet::App::OriginPolicy.owned?(
        "https://crm.example.com", "crm.example.com", [] of String, "crm", false, empty_hosting
      ).should be_true
      Facet::App::OriginPolicy.owned?(
        "http://crm.example.com", "crm.example.com", [] of String, "crm", false, empty_hosting
      ).should be_false
      Facet::App::OriginPolicy.owned?(
        "https://crm.example.com:8443", "crm.example.com", [] of String, "crm", false, empty_hosting
      ).should be_false

      # requires the redirect port to match exactly
      redirects = ["https://partner.example.org:8443/cb"]
      Facet::App::OriginPolicy.owned?(
        "https://partner.example.org:8443", nil, redirects, "app", false, empty_hosting
      ).should be_true
      Facet::App::OriginPolicy.owned?(
        "https://partner.example.org:9443", nil, redirects, "app", false, empty_hosting
      ).should be_false
      Facet::App::OriginPolicy.owned?(
        "https://partner.example.org", nil, redirects, "app", false, empty_hosting
      ).should be_false

      # rejects an arbitrary loopback origin for a non-loopback app
      Facet::App::OriginPolicy.owned?(
        "http://localhost:5173", "crm.example.com", ["https://partner.example.org/cb"], "crm", false, empty_hosting
      ).should be_false
      Facet::App::OriginPolicy.owned?(
        "http://localhost:5173", nil, ["https://partner.example.org/cb"], "crm", false, empty_hosting
      ).should be_false

      # accepts loopback origins when the app has a matching loopback rule
      wildcard = ["http://localhost:*"]
      Facet::App::OriginPolicy.owned?(
        "http://localhost:5173", nil, wildcard, "cli", true, empty_hosting
      ).should be_true
      Facet::App::OriginPolicy.owned?(
        "http://localhost", nil, wildcard, "cli", true, empty_hosting
      ).should be_true
      Facet::App::OriginPolicy.owned?(
        "https://localhost:5173", nil, wildcard, "cli", true, empty_hosting
      ).should be_false

      pinned = ["http://localhost:5173/cb"]
      Facet::App::OriginPolicy.owned?(
        "http://localhost:5173", nil, pinned, "cli", true, empty_hosting
      ).should be_true
      Facet::App::OriginPolicy.owned?(
        "http://localhost:5174", nil, pinned, "cli", true, empty_hosting
      ).should be_false

      # requires the automatic origin port to match
      hosting = origin_hosting_config("app_hosting:\n  domains:\n    - \"http://*.apps.localhost:3443\"\n")
      Facet::App::OriginPolicy.owned?(
        "http://medtech.apps.localhost:3443", nil, [] of String, "medtech", false, hosting
      ).should be_true
      Facet::App::OriginPolicy.owned?(
        "http://medtech.apps.localhost:4443", nil, [] of String, "medtech", false, hosting
      ).should be_false
      Facet::App::OriginPolicy.owned?(
        "http://medtech.apps.localhost", nil, [] of String, "medtech", false, hosting
      ).should be_false
      Facet::App::OriginPolicy.owned?(
        "http://medtech.apps.localhost:3443", nil, [] of String, "medtech", true, hosting
      ).should be_false

      # refuses an origin with an invalid shape
      Facet::App::OriginPolicy.owned?(
        "https://crm.example.com/path", "crm.example.com", [] of String, "crm", false, empty_hosting
      ).should be_false
    end
  end
end
