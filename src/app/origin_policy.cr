# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../util/redirect_uri"
require "./address"

module Facet
  module App
    # The `app.App` `allowed_origins` rules: the shape predicate shared with
    # the Lua authoring hook, and the ownership predicate enforced by the
    # hook, `OAuth::OriginCache`, and `OAuth::Authorize`.
    #
    # An origin belongs to an app when its scheme, host, and port match one
    # of:
    #
    # - the app's custom `host` (`https`, no port);
    # - a registered `redirect_uris` entry (same scheme, host, and port; a
    #   `*` port on an http loopback redirect accepts any port);
    # - an automatic origin derived from `app_hosting.domains` for the slug
    #   (unless the app is `no_asset`).
    #
    # A loopback origin is not accepted for every app. It is owned only when
    # one of the app's own rules is loopback, with the same scheme and port
    # rule. Any origin outside those rules is refused.
    #
    # The CORS handler echoes a registered origin on the token endpoint and
    # the API. The hook blocks app-scoped callers from editing the origin
    # fields, and the ownership rule prevents an arbitrary origin from
    # entering the allowlist even on an operator write.
    module OriginPolicy
      # One owned `(scheme, host, port)` origin rule. A `*` port matches any
      # origin port; every other port matches the exact raw port text.
      record Rule, scheme : String, host : String, port : String? do
        def matches?(parsed : Util::RedirectUri::Parsed) : Bool
          return false unless scheme == parsed.scheme && host == parsed.host
          port == "*" || port == parsed.port
        end
      end

      # Shape rule for one entry of the `app.App` `allowed_origins` field: a
      # bare origin — `scheme://host[:port]` — with no path, userinfo, query,
      # fragment, or wildcard. The scheme follows the host: `https` on any
      # host, `http` on a loopback host only.
      def self.valid_origin?(value : String) : Bool
        parsed = Util::RedirectUri.parse(value) || return false
        return false unless parsed.path.empty?
        return false if parsed.port == "*" || value.includes?('*')
        return false if parsed.scheme == "http" && !Util::RedirectUri.loopback_host?(parsed.host)
        if port = parsed.port
          return false unless port.matches?(/\A\d{1,5}\z/) && port.to_i <= 65535
        end
        true
      rescue
        false
      end

      # True when `origin` is a valid bare origin owned by the app described
      # by `host`, `redirect_uris`, `slug`, and `no_asset`.
      def self.owned?(
        origin : String,
        host : String?,
        redirect_uris : Array(String),
        slug : String?,
        no_asset : Bool,
        app_hosting : Address::Config,
      ) : Bool
        return false unless valid_origin?(origin)
        parsed = Util::RedirectUri.parse(origin) || return false

        owned_rules(host, redirect_uris, slug, no_asset, app_hosting).any?(&.matches?(parsed))
      end

      # The `(scheme, host, port)` rules the app owns. The custom host has no
      # port; redirect URIs and automatic origins carry their parsed port.
      private def self.owned_rules(
        host : String?,
        redirect_uris : Array(String),
        slug : String?,
        no_asset : Bool,
        app_hosting : Address::Config,
      ) : Set(Rule)
        rules = Set(Rule).new
        add_custom_host(rules, host)
        redirect_uris.each do |uri|
          next unless parsed = Util::RedirectUri.parse(uri)
          rules << Rule.new(parsed.scheme, parsed.host, parsed.port)
        end
        add_automatic_rules(rules, slug, no_asset, app_hosting)
        rules
      end

      private def self.add_custom_host(
        rules : Set(Rule),
        host : String?,
      ) : Nil
        return unless host
        bare = host.strip.downcase
        rules << Rule.new("https", bare, nil) unless bare.empty?
      end

      private def self.add_automatic_rules(
        rules : Set(Rule),
        slug : String?,
        no_asset : Bool,
        app_hosting : Address::Config,
      ) : Nil
        return if no_asset || slug.nil? || slug.empty?
        app_hosting.origins_for(slug).each do |origin|
          next unless parsed = Util::RedirectUri.parse(origin)
          rules << Rule.new(parsed.scheme, parsed.host, parsed.port)
        end
      end
    end
  end
end
