# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../config"
require "../util/cache_freshness"
require "../util/bounded_cache"

module Facet
  module IAM
    # Process-local cache for `iam.Roles` projection content.
    #
    # Role content is read on every authenticated request (the `AuthHandler`
    # builders), on every credential-less request (the anonymous fallback),
    # on every static API-key request (`IAM::ApiKey.verify`), and on the
    # login / refresh / MCP / OAuth-consent / assistant-gate paths. All of
    # them read through `IAM::Helpers.find_role_content`, which delegates
    # here — the cache is transparent to every caller.
    #
    # Follows the invalidate-only contract shared with the doctype
    # definition cache, the OAuth origin cache, and the app-host cache:
    #
    # - `Event::Subscriber::RoleCache` listens on `fanout:iam.Roles:*` and
    #   evicts the mutated role's entry on every create / update / delete.
    # - Entries carry the monotonic stamp of their load and reload on reads
    #   past `cache.staleness_ttl_s` (`Util::CacheFreshness`) — the
    #   lost-fanout backstop that caps worst-case staleness. `0` disables
    #   the bound (fanout-only invalidation).
    #
    # Two implementations exist:
    # - `PassThrough` — the default. Every fetch loads from PostgreSQL. Used
    #   by CLI commands and by the spec suite (the test config sets the
    #   bound to `0`, and examples truncate the projections table, so a
    #   live process cache would serve wiped rows mid-suite).
    # - `ProcessCache` — mutex-guarded, installed by `main.cr` for the
    #   server command so Pub/Sub-driven evictions are visible across
    #   fibers.
    #
    # Cached values are shared read-only across fibers — callers must never
    # mutate the returned `JSON::Any`.
    module RoleStore
      # Abstract cache interface. Mirrors `Doctype::DefinitionCache`.
      module Cache
        abstract def fetch(qualified_id : String, & : -> JSON::Any?) : JSON::Any?
        abstract def clear : Nil
        abstract def clear_key(qualified_id : String) : Nil
      end

      # Loads on every fetch — no caching. The default for CLI commands and
      # the spec suite.
      class PassThrough
        include Cache

        def fetch(qualified_id : String, & : -> JSON::Any?) : JSON::Any?
          yield
        end

        def clear : Nil
        end

        def clear_key(qualified_id : String) : Nil
        end
      end

      # Process-wide cache with separate LRU bounds for role content and
      # keyed misses. Both entry types use `cache.staleness_ttl_s` and can be
      # removed by `sweep_expired` without a read of their keys.
      class ProcessCache
        include Cache

        DEFAULT_HIT_CAPACITY  = 256
        DEFAULT_MISS_CAPACITY =  64

        @hits : Util::BoundedCache(String, JSON::Any)
        @misses : Util::BoundedCache(String, Bool)
        @mutex : Mutex

        def initialize(
          hit_capacity : Int32 = DEFAULT_HIT_CAPACITY,
          miss_capacity : Int32 = DEFAULT_MISS_CAPACITY,
          clock : Proc(Time::Instant) = -> { Time.instant },
        )
          ttl = -> { Util::CacheFreshness.configured_ttl }
          @hits = Util::BoundedCache(String, JSON::Any).new(
            max_entries: hit_capacity, ttl: ttl, clock: clock
          )
          @misses = Util::BoundedCache(String, Bool).new(
            max_entries: miss_capacity, ttl: ttl, clock: clock
          )
          @mutex = Mutex.new
        end

        def fetch(qualified_id : String, & : -> JSON::Any?) : JSON::Any?
          # The load stays under the mutex so concurrent misses load only once.
          @mutex.synchronize do
            if entry = @hits.get(qualified_id)
              next entry
            end
            next nil if @misses.get(qualified_id)

            loaded = yield
            if loaded
              @misses.delete(qualified_id)
              @hits.put(qualified_id, loaded)
            else
              @hits.delete(qualified_id)
              @misses.put(qualified_id, true)
            end
            loaded
          end
        end

        def clear : Nil
          @mutex.synchronize do
            @hits.clear
            @misses.clear
          end
        end

        def clear_key(qualified_id : String) : Nil
          @mutex.synchronize do
            @hits.delete(qualified_id)
            @misses.delete(qualified_id)
          end
        end

        def sweep_expired : Int32
          @mutex.synchronize do
            @hits.sweep_expired + @misses.sweep_expired
          end
        end
      end

      class_getter cache : Cache { PassThrough.new }

      # Allows swapping the cache implementation (`main.cr` installs the
      # `ProcessCache` for the server command).
      def self.cache=(impl : Cache)
        @@cache = impl
      end

      # Fetches the raw `content` of one `iam.Roles` projection by its
      # qualified id (e.g. `iam.Roles.anonymous`) through the configured
      # cache. Returns `nil` when the role does not exist or is deleted.
      def self.fetch(db : DB::Connection, qualified_id : String) : JSON::Any?
        cache.fetch(qualified_id) { load_from_db(db, qualified_id) }
      end

      # Evicts one role's entry (content and keyed miss). Called by the
      # `Event::Subscriber::RoleCache` fanout subscriber on every
      # `iam.Roles` mutation.
      def self.invalidate(qualified_id : String) : Nil
        cache.clear_key(qualified_id)
      end

      # Removes expired entries when the server process cache is active.
      # The pass-through cache has no entries to sweep.
      def self.sweep_expired : Int32
        active = cache
        active.is_a?(ProcessCache) ? active.sweep_expired : 0
      end

      # ── Private ──────────────────────────────────────────────────────

      private def self.load_from_db(db : DB::Connection, qualified_id : String) : JSON::Any?
        db.query_one?(
          "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Roles' AND id = $1 AND deleted_at IS NULL",
          qualified_id,
          as: JSON::Any,
        )
      end
    end
  end
end
