# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../util/cache_freshness"
require "../util/bounded_cache"
require "../util/qualified_ref"
require "./doctype_definition"
require "../mutation/client"
require "../error"

module Facet
  module Doctype
    # Abstract cache interface for doctype definitions.
    #
    # Two implementations exist:
    # - `RequestCache` — fiber-local per-request cache (active by default)
    # - `ProcessDefinitionCache` — long-lived process-wide cache with
    #   fanout-driven eviction plus a staleness bound (`main.cr` swaps it
    #   in for the server command)
    module DefinitionCache
      abstract def fetch(doctype_id : String, & : -> DoctypeDefinition?) : DoctypeDefinition?
      abstract def clear : Nil
      abstract def clear_key(doctype_id : String) : Nil
    end

    # Fiber-local per-request cache for doctype definitions.
    #
    # Lives only for the duration of a single request. Automatically
    # invalidated when the fiber finishes.
    class RequestDefinitionCache
      include DefinitionCache

      private def cache_store : Hash(String, DoctypeDefinition?)
        cache = Fiber.current.definition_cache
        if cache.nil?
          cache = {} of String => DoctypeDefinition?
          Fiber.current.definition_cache = cache
        end
        cache
      end

      def fetch(doctype_id : String, & : -> DoctypeDefinition?) : DoctypeDefinition?
        store = cache_store
        if store.has_key?(doctype_id)
          store[doctype_id]
        else
          value = yield
          store[doctype_id] = value
          value
        end
      end

      def clear : Nil
        Fiber.current.definition_cache.try(&.clear)
      end

      def clear_key(doctype_id : String) : Nil
        Fiber.current.definition_cache.try(&.delete(doctype_id))
      end
    end

    # Process-wide cache for doctype definitions.
    #
    # Hits and keyed misses have separate LRU bounds. Entries expire at
    # `cache.staleness_ttl_s`; reads and `sweep_expired` remove them. Explicit
    # `clear` and `clear_key` invalidation keep priority over the TTL.
    #
    # Used in production (see `main.cr`) so that doctype-definition evictions
    # issued from one request are visible to subsequent requests on other
    # fibers. The fiber-local `RequestDefinitionCache` still sits atop this
    # one within a single request to avoid re-locking for repeated fetches.
    class ProcessDefinitionCache
      include DefinitionCache

      DEFAULT_HIT_CAPACITY  = 1024
      DEFAULT_MISS_CAPACITY =  256

      @hits : Util::BoundedCache(String, DoctypeDefinition)
      @misses : Util::BoundedCache(String, Bool)
      @mutex : Mutex

      def initialize(
        hit_capacity : Int32 = DEFAULT_HIT_CAPACITY,
        miss_capacity : Int32 = DEFAULT_MISS_CAPACITY,
        clock : Proc(Time::Instant) = -> { Time.instant },
      )
        ttl = -> { Util::CacheFreshness.configured_ttl }
        @hits = Util::BoundedCache(String, DoctypeDefinition).new(
          max_entries: hit_capacity, ttl: ttl, clock: clock
        )
        @misses = Util::BoundedCache(String, Bool).new(
          max_entries: miss_capacity, ttl: ttl, clock: clock
        )
        @mutex = Mutex.new
      end

      def fetch(doctype_id : String, & : -> DoctypeDefinition?) : DoctypeDefinition?
        # The load stays under the mutex so concurrent misses load only once.
        @mutex.synchronize do
          if hit = @hits.get(doctype_id)
            next hit
          end
          next nil if @misses.get(doctype_id)

          loaded = yield
          if loaded
            @misses.delete(doctype_id)
            @hits.put(doctype_id, loaded)
          else
            @hits.delete(doctype_id)
            @misses.put(doctype_id, true)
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

      def clear_key(doctype_id : String) : Nil
        @mutex.synchronize do
          @hits.delete(doctype_id)
          @misses.delete(doctype_id)
        end
      end

      def sweep_expired : Int32
        @mutex.synchronize do
          @hits.sweep_expired + @misses.sweep_expired
        end
      end
    end

    # Central store for fetching doctype definitions from the projections table.
    #
    # All code that needs a `Doctype::DoctypeDefinition` should go through
    # this module instead of duplicating the SQL query.
    #
    # ## Caching
    #
    # The `fetch` method automatically uses a fiber-local request cache.
    # No caller changes needed — it's transparent.
    #
    # In production the process-wide `ProcessDefinitionCache` sits beneath
    # the request cache; its entries carry a staleness bound
    # (`cache.staleness_ttl_s`) so a lost Pub/Sub eviction can only delay
    # a refresh by that window.
    module DefinitionStore
      # Outcome of an uncached definition lookup. Unlike `fetch_uncached`,
      # this distinguishes a missing row from a row that cannot be read or
      # parsed, so callers that remove indexes can fail closed on read errors.
      enum LookupStatus
        Found
        Missing
        Unreadable
      end

      # Result of `lookup_uncached`.
      record LookupResult,
        status : LookupStatus,
        definition : Doctype::DoctypeDefinition? = nil,
        error : String? = nil do
        def found? : Bool
          status.found?
        end

        def missing? : Bool
          status.missing?
        end

        def unreadable? : Bool
          status.unreadable?
        end
      end

      class_getter cache : DefinitionCache { RequestDefinitionCache.new }

      # Allows swapping the cache implementation (e.g. for Redis).
      def self.cache=(impl : DefinitionCache)
        @@cache = impl
      end

      # Fetches a parsed `DoctypeDefinition` by its qualified ID
      # (e.g. `"production.WorkOrder"`).
      #
      # Uses the configured cache transparently. In tests this is the
      # fiber-local `RequestDefinitionCache`; in production it is a
      # `ProcessDefinitionCache` so that Pub/Sub-driven evictions are visible
      # process-wide.
      # Returns `nil` if the doctype does not exist, is deleted, or the
      # stored definition is corrupt.
      def self.fetch(
        db : DB::Connection,
        doctype_id : String,
      ) : Doctype::DoctypeDefinition?
        cached = cache.fetch(doctype_id) { load_from_db(db, doctype_id) }
        cached
      end

      # Fetches a parsed `DoctypeDefinition` or produces a `ServiceError`.
      # For the singleton unknown-doctype path that every CRUD service
      # shares: an absent or corrupt definition becomes
      # `ServiceError(status, message)`.
      #
      # *message* defaults to `"Unknown doctype: #{doctype_id}"`.
      # Returns `DoctypeDefinition` on success, `Facet::ServiceError` when
      # the doctype does not exist, is deleted, or is corrupt.
      def self.fetch!(
        db : DB::Connection,
        doctype_id : String,
        message : String? = nil,
        status : Int32 = 404,
      ) : Doctype::DoctypeDefinition | Facet::ServiceError
        fetch(db, doctype_id) || Facet::ServiceError.new(status, message || "Unknown doctype: #{doctype_id}")
      end

      # Resolves a caller-supplied qualified doctype (`domain.Doctype`) to its
      # parts and definition. Returns the shared `400` for a malformed name
      # and `404` for an unknown doctype.
      def self.resolve_qualified(
        db : DB::Connection,
        qualified_doctype : String,
      ) : {String, String, DoctypeDefinition} | Facet::ServiceError
        split = Util::QualifiedRef.split_doctype?(qualified_doctype)
        return invalid_qualified_error(qualified_doctype) unless split
        domain, doc_type = split

        defn = fetch(db, qualified_doctype)
        return not_found_error(qualified_doctype) unless defn
        {domain, doc_type, defn}
      end

      # Same as `resolve_qualified`, but fetches the definition and its row
      # state in one uncached read (the drift anchor `Doctype::Reproject`
      # needs).
      def self.resolve_qualified_with_state(
        db : DB::Connection,
        qualified_doctype : String,
      ) : {String, String, DoctypeDefinition, String} | Facet::ServiceError
        split = Util::QualifiedRef.split_doctype?(qualified_doctype)
        return invalid_qualified_error(qualified_doctype) unless split
        domain, doc_type = split

        fetched = fetch_with_state(db, qualified_doctype)
        return not_found_error(qualified_doctype) unless fetched
        defn, state = fetched
        {domain, doc_type, defn, state}
      end

      # Fetches a definition bypassing all caches (for doctype updates
      # that need to see the latest persisted state).
      def self.fetch_uncached(
        db : DB::Connection,
        doctype_id : String,
      ) : Doctype::DoctypeDefinition?
        load_from_db(db, doctype_id)
      end

      # Fetches a definition bypassing all caches and reports whether the
      # row is missing, unreadable, or parsed. A database error is reported
      # as `Unreadable` with its message, so callers that drop indexes can
      # fail closed instead of treating the error as a missing definition.
      def self.lookup_uncached(
        db : DB::Connection,
        doctype_id : String,
      ) : LookupResult
        row = db.query_one?(
          <<-SQL,
            SELECT content FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
            AND deleted_at IS NULL
          SQL
          doctype_id,
        ) do |rs|
          rs.read(JSON::Any)
        end

        return LookupResult.new(LookupStatus::Missing) if row.nil?

        begin
          definition = Doctype::DoctypeDefinition.from_json(row)
          LookupResult.new(LookupStatus::Found, definition)
        rescue ex : JSON::ParseException
          LookupResult.new(LookupStatus::Unreadable, nil, ex.message)
        end
      rescue ex
        LookupResult.new(LookupStatus::Unreadable, nil, "#{ex.class}: #{ex.message || "(no message)"}")
      end

      # Fetches the raw `content` and `meta` JSON values for a doctype
      # definition. Used by `Doctype::Update` for diff computation.
      #
      # Bypasses the cache since raw JSON is needed, not parsed.
      # Returns `nil` if the doctype does not exist or is deleted.
      def self.fetch_raw(
        db : DB::Connection,
        doctype_id : String,
      ) : {JSON::Any, JSON::Any}?
        row = db.query_one?(
          <<-SQL,
            SELECT content, meta FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
            AND deleted_at IS NULL
          SQL
          doctype_id
        ) do |rs|
          {rs.read(JSON::Any), rs.read(JSON::Any)}
        end

        row
      end

      # Reads the projection `state` (the ULID of the last mutation) for a
      # doctype definition row. `Doctype::Update` returns it as the unchanged
      # re-save's `mutation_id` — the same ETag validator a write carries.
      # Returns `nil` if the doctype does not exist or is deleted.
      def self.fetch_state(
        db : DB::Connection,
        doctype_id : String,
      ) : String?
        db.query_one?(
          <<-SQL,
            SELECT state FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
            AND deleted_at IS NULL
          SQL
          doctype_id, as: String
        )
      end

      # Fetches the parsed definition together with the definition row's
      # `state` in one query, bypassing every cache.
      # `Doctype::Reproject` pairs the definition it computes from with the
      # state it drift-checks against, so the two must come from one row
      # read — a cache could serve a definition older than the state.
      # Returns `nil` if the doctype does not exist, is deleted, or the
      # stored definition is corrupt.
      def self.fetch_with_state(
        db : DB::Connection,
        doctype_id : String,
      ) : {Doctype::DoctypeDefinition, String}?
        row = db.query_one?(
          <<-SQL,
            SELECT content, state FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
            AND deleted_at IS NULL
          SQL
          doctype_id
        ) do |rs|
          {rs.read(JSON::Any), rs.read(String)}
        end

        return nil if row.nil?

        content, state = row
        {Doctype::DoctypeDefinition.from_json(content), state}
      rescue JSON::ParseException
        nil
      end

      # Invalidates a single doctype entry in the cache.
      # Called after a doctype update to ensure subsequent reads get the
      # new definition.
      def self.invalidate(doctype_id : String) : Nil
        cache.clear_key(doctype_id)
      end

      # Removes expired entries when the server process cache is active.
      # Request-local caches have no process-wide expiry work.
      def self.sweep_expired : Int32
        active = cache
        active.is_a?(ProcessDefinitionCache) ? active.sweep_expired : 0
      end

      # ── Private ──────────────────────────────────────────────────────

      private def self.invalid_qualified_error(qualified_doctype : String) : Facet::ServiceError
        Facet::ServiceError.new(400, "Invalid qualified doctype '#{qualified_doctype}' (expected 'domain.Doctype')")
      end

      private def self.not_found_error(qualified_doctype : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Doctype #{qualified_doctype} not found")
      end

      # Loads a doctype definition from the database.
      private def self.load_from_db(
        db : DB::Connection,
        doctype_id : String,
      ) : Doctype::DoctypeDefinition?
        row = db.query_one?(
          <<-SQL,
            SELECT content FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
            AND deleted_at IS NULL
          SQL
          doctype_id
        ) do |rs|
          rs.read(JSON::Any)
        end

        return nil if row.nil?

        Doctype::DoctypeDefinition.from_json(row)
      rescue JSON::ParseException
        nil
      end
    end
  end
end
