# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "./pattern_subscriber"
require "../../iam/oidc/provider_store"
require "../../iam/oidc/discovery"

module Facet
  module Event
    module Subscriber
      # Process-wide Redis Pub/Sub listener that invalidates the OIDC
      # provider list and discovery caches when an `iam.OIDCProvider`
      # mutation is published.
      #
      # One pattern covers every provider create, update, and delete. The
      # subscriber never rebuilds either cache. Standard events carry only a
      # document id, so they clear every discovery issuer. An event that
      # carries explicit issuer data can invalidate only the affected issuers;
      # an update must name both the current and previous issuer.
      #
      # Started in `Facet::Boot.start_cache_subscribers` alongside the
      # other cache subscribers, before HTTP routes mount.
      class OidcProviderCache < PatternSubscriber
        Log = ::Log.for("facet.event.subscriber.oidc_provider_cache")

        PATTERN = "fanout:iam.OIDCProvider:*"

        def initialize(redis_url : String, service_id : String)
          super(redis_url, service_id, "OidcProviderCache")
        end

        def patterns : Tuple(String)
          {PATTERN}
        end

        # Any mutation drops the cached provider list. Discovery invalidation
        # is issuer-targeted only when the event identifies every affected
        # issuer; the normal document-id event clears all discovery entries.
        def handle_message(channel : String, message : String) : Nil
          Facet::IAM::OIDC::ProviderStore.invalidate
          issuers = affected_issuers(message)
          if issuers.empty?
            Facet::IAM::OIDC::Discovery.invalidate
          else
            issuers.each { |issuer| Facet::IAM::OIDC::Discovery.invalidate(issuer) }
          end
          Log.debug { "Invalidated OIDC provider cache (channel=#{channel})" }
        end

        private def affected_issuers(message : String) : Array(String)
          raw = JSON.parse(message)
          content = raw["c"]? || raw
          issuers = [] of String
          {"issuer", "previous_issuer"}.each do |key|
            value = content[key]?.try(&.as_s?)
            issuers << value if value && !value.empty? && !issuers.includes?(value)
          end

          event = raw["h"]?.try(&.["event"]?).try(&.as_s?)
          # An issuer edit must remove both the old and new cache entries.
          return [] of String if event == "updated" && issuers.size != 2
          # A custom action has no declared issuer-change contract.
          if event && !{"created", "updated", "deleted"}.includes?(event)
            return [] of String
          end
          issuers
        rescue ex : Exception
          # A malformed payload must not leave discovery data reachable.
          Log.warn { "Invalid OIDC provider event payload; clearing all discovery caches (#{ex.class})" }
          [] of String
        end
      end
    end
  end
end
