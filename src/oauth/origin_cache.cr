# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "json"
require "redis"
require "../database"
require "../app/origin_policy"
require "../util/invalidate_only_cache"

module Facet
  module OAuth
    # Process-wide cache of `allowed_origins → app_id` mappings.
    #
    # The CORS handler (`OAuth::Cors`) consults this cache to decide whether
    # an `Origin` header on a request to `/OAuth/token` or `/Api/*` is
    # registered. Without this cache the CORS handler would re-query the
    # `app.App` projections on **every** API request — an unacceptable cost.
    #
    # ## Invalidation
    #
    # `Event::Subscriber::AppCache` mirrors `DoctypeCache`: a process-wide
    # Redis Pub/Sub listener on `fanout:app.App:*` calls `mark_stale` here.
    # The next `origin_allowed?` call rebuilds the cache lazily from the DB.
    # This **invalidate-only** pattern mirrors `Doctype::DefinitionStore` /
    # `Replication::Manager` — never eager rebuild, always lazy on read.
    #
    # A fanout can be lost (a mutation published while Redis was down), so
    # the cache also carries the monotonic stamp of its last rebuild and
    # treats reads past `cache.staleness_ttl_s` as stale — see
    # `Util::CacheFreshness`. The bound caps worst-case staleness instead
    # of letting it persist until restart.
    #
    # ## Thread safety
    #
    # Concurrent fibers may read and rebuild simultaneously. The cache uses
    # a `Mutex` to make the read path atomic; rebuilds may be duplicated
    # under contention, which is safe (idempotent DB reads, same values).
    class OriginCache
      Log = ::Log.for("facet.oauth.origin_cache")

      # Rebuilds the `allowed_origins → app_id` snapshot from the live
      # `app.App` projections.
      private class Cache < Util::InvalidateOnlyCache(Hash(String, String))
        # Includes only `status = 'active'` apps — a disabled app's origins
        # no longer receive CORS permission, which mirrors the AuthHandler's
        # gating on `active` status for token verification.
        protected def rebuild : Hash(String, String)
          rebuilt = {} of String => String
          conflicts = Set(String).new
          app_hosting = Facet::Config.instance.app_hosting
          Database.with_db(:read_only) do |db|
            db.query(
              <<-SQL
                SELECT id, content->'allowed_origins', content->'redirect_uris',
                       content->>'host', content->>'slug', content->>'no_asset'
                FROM projections
                WHERE domain = 'app' AND doc_type = 'App'
                  AND content->>'status' = 'active'
                  AND deleted_at IS NULL
              SQL
            ) do |rs|
              rs.each do
                id = rs.read(String)
                origins_raw = rs.read(JSON::Any?)
                redirects_raw = rs.read(JSON::Any?)
                host = rs.read(String?)
                slug = rs.read(String?)
                no_asset = rs.read(String?) == "true"
                redirect_uris = string_array(redirects_raw)

                if origins_raw && (list = origins_raw.as_a?)
                  list.each do |o|
                    if s = o.as_s?
                      bind_stored_origin(rebuilt, conflicts, s, id, host, redirect_uris, slug, no_asset, app_hosting)
                    end
                  end
                end

                if !no_asset && slug && app_hosting.enabled?
                  app_hosting.origins_for(slug).each do |origin|
                    bind_origin(rebuilt, conflicts, origin, id)
                  end
                end
              end
            end
          end
          conflicts.each { |origin| rebuilt.delete(origin) }
          unless conflicts.empty?
            ambiguous = conflicts.to_a.sort.join(",")
            Log.warn { "Origin cache dropped #{conflicts.size} ambiguous origin(s): #{ambiguous}" }
          end
          Log.debug { "Origin cache rebuilt (#{rebuilt.size} origins)" }
          rebuilt
        rescue ex : Exception
          Log.error { "Origin cache rebuild failed: #{ex.message}; serving empty cache" }
          {} of String => String
        end

        # Binds one stored origin only when it belongs to the app. A row that
        # bypassed the authoring hook with an unowned origin (legacy data or a
        # direct write) never enters the CORS/WebSocket allowlist.
        private def bind_stored_origin(
          rebuilt : Hash(String, String),
          conflicts : Set(String),
          origin : String,
          app_id : String,
          host : String?,
          redirect_uris : Array(String),
          slug : String?,
          no_asset : Bool,
          app_hosting : ::Facet::App::Address::Config,
        ) : Nil
          unless ::Facet::App::OriginPolicy.owned?(origin, host, redirect_uris, slug, no_asset, app_hosting)
            Log.debug { "Origin cache skipped unowned origin '#{origin}' for app #{app_id}" }
            return
          end
          bind_origin(rebuilt, conflicts, origin, app_id)
        end

        # Reads a JSON string array from a projection column; a missing or
        # non-array value yields an empty array.
        private def string_array(raw : JSON::Any?) : Array(String)
          return [] of String if raw.nil?
          raw.as_a?.try(&.compact_map(&.as_s?)) || [] of String
        end

        # Binds one origin to one app. Duplicate origins across apps are
        # dropped from the cache after the rebuild — fail closed.
        private def bind_origin(
          rebuilt : Hash(String, String),
          conflicts : Set(String),
          origin : String,
          app_id : String,
        ) : Nil
          existing = rebuilt[origin]?
          if existing && existing != app_id
            conflicts << origin
          else
            rebuilt[origin] = app_id
          end
        end
      end

      @@cache = Cache.new

      # Returns true when the given origin (scheme://host[:port]) is
      # registered as an `allowed_origins` entry on at least one `app.App`
      # projection. The matching app's id is exposed via `app_for_origin`
      # for callers that need it (e.g. `/OAuth/token` to narrow CORS
      # by the request's `client_id`).
      def self.origin_allowed?(origin : String) : Bool
        !@@cache.fetch[origin]?.nil?
      end

      # Returns the app_id bound to this origin, or nil if the origin is not
      # registered. O(1) hash lookup.
      def self.app_for_origin(origin : String) : String?
        @@cache.fetch[origin]?
      end

      # Marks the cache stale so the next read rebuilds from the DB.
      # Called by the `Event::Subscriber::AppCache` Pub/Sub listener on
      # every `app.App` mutation event.
      def self.mark_stale : Nil
        @@cache.mark_stale
        Log.debug { "Origin cache marked stale" }
      end

      # Forces a rebuild on the next read. Alias for `mark_stale`, used by
      # specs that mutate `app.App` rows directly without going through the
      # event system.
      def self.reset : Nil
        mark_stale
      end
    end
  end
end
