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
    # An origin belongs to an app when its scheme and host match one of:
    #
    # - the app's custom `host` (served as `https`);
    # - a registered `redirect_uris` entry;
    # - an automatic origin derived from `app_hosting.domains` for the slug
    #   (unless the app is `no_asset`);
    #
    # or when the origin is a loopback origin (`localhost`, `*.localhost`,
    # `127.0.0.1`, `::1`). A remote origin on any other host is refused.
    #
    # The CORS handler echoes a registered origin on the token endpoint and
    # the API. The hook blocks app-scoped callers from editing the origin
    # fields, and the ownership rule prevents an arbitrary origin from
    # entering the allowlist even on an operator write.
    module OriginPolicy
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
        return true if Util::RedirectUri.loopback_host?(parsed.host)

        owned = owned_hosts(host, redirect_uris, slug, no_asset, app_hosting)
        owned.includes?({parsed.scheme, parsed.host})
      end

      # The `(scheme, host)` pairs the app owns. Ports are excluded because
      # the stored custom host carries none; the origin shape rule still
      # validates any port present in the origin.
      private def self.owned_hosts(
        host : String?,
        redirect_uris : Array(String),
        slug : String?,
        no_asset : Bool,
        app_hosting : Address::Config,
      ) : Set({String, String})
        hosts = Set({String, String}).new
        add_custom_host(hosts, host)
        redirect_uris.each do |uri|
          next unless parsed = Util::RedirectUri.parse(uri)
          hosts << {parsed.scheme, parsed.host}
        end
        add_automatic_hosts(hosts, slug, no_asset, app_hosting)
        hosts
      end

      private def self.add_custom_host(
        hosts : Set({String, String}),
        host : String?,
      ) : Nil
        return unless host
        bare = host.strip.downcase
        hosts << {"https", bare} unless bare.empty?
      end

      private def self.add_automatic_hosts(
        hosts : Set({String, String}),
        slug : String?,
        no_asset : Bool,
        app_hosting : Address::Config,
      ) : Nil
        return if no_asset || slug.nil? || slug.empty?
        app_hosting.origins_for(slug).each do |origin|
          next unless parsed = Util::RedirectUri.parse(origin)
          hosts << {parsed.scheme, parsed.host}
        end
      end
    end
  end
end
