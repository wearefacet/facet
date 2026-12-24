# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "digest/sha256"
require "../config"
require "../util/cache_freshness"
require "../rbac/app_scope"
require "../rbac/grant_resolver"
require "../iam/helpers"
require "./discovery"

module Facet
  module App
    # Process-wide cache for the app discovery payload.
    #
    # An agent and an app call discovery often — every build step, every app
    # boot, every SDK reload — and the payload covers all resources of the
    # app in one answer. The body is a pure function of `(app_id, role_id)`:
    # the gate (`role_usable?`), the effective scope, the field mask
    # (`visible_tags`), and the action filter all derive from the app
    # content, the role content, and the definitions — nothing depends on
    # the account, and scope aliases stay aliases. The account therefore is
    # not part of the key; the per-account `?role=` assignment check stays
    # in the route, outside this cache.
    #
    # Follows the shared **invalidate-only** contract (`Util::CacheFreshness`):
    # a fanout marks stale, the next read rebuilds, and reads past
    # `cache.staleness_ttl_s` rebuild. The subscriber is never rebuilt here —
    # the hooks below only evict or bump:
    #
    # - `Event::Subscriber::AppCache` (`fanout:app.App:*`) — `invalidate_app`
    #   drops every entry of that app id (a grant change re-answers).
    # - `Event::Subscriber::RoleCache` (`fanout:iam.Roles:*`) —
    #   `invalidate_role` drops every entry of that role id (a
    #   `visible_tags` change re-masks the fields).
    # - `Event::Subscriber::DoctypeCache` on `fanout:core.DocType:*` and
    #   `fanout:core.Domain:*` — `bump_generation`. A definition change or a
    #   domain publish can change any entry, and a domain-wide grant gains
    #   new doctypes, so the bump is global; entries with an older
    #   generation are stale on their next read. Same shape as
    #   `AgentTools.mark_stale` / `@@generation`.
    #
    # A refused caller (`usable == false` — the role cannot open the app, the
    # role row is gone, the app is not active) is cached too, so a repeated
    # 404 does not rebuild on every call. Non-usable entries answer 404 and
    # carry no body or ETag.
    #
    # Size bound: at most one entry per `(app, role)` pair, so the map is
    # bounded by apps × roles — no LRU is needed. Single-flight is
    # deliberately absent: two concurrent misses both rebuild, and the last
    # write wins; a rebuild that started before a generation bump stores an
    # entry whose generation is older than the live one, so the next read
    # sees it as stale and rebuilds again.
    module DiscoveryCache
      Log = ::Log.for("facet.app.discovery_cache")

      # One cached answer. `body` is the serialized JSON — serialize once,
      # serve the bytes. `etag` is the unquoted strong validator (SHA-256 of
      # the body, hex, first 32 chars); the route quotes it on the wire.
      # `usable == false` entries answer 404 and leave `body`/`etag` empty.
      # `generation` pins the doctype/domain state the body was built from;
      # `built_at` drives the staleness bound.
      record Entry,
        body : String,
        etag : String,
        usable : Bool,
        generation : Int64,
        built_at : Time::Instant

      @@store : Hash({String, String}, Entry) = {} of {String, String} => Entry
      @@generation : Int64 = 0
      @@mutex : Mutex = Mutex.new

      # Returns the cached entry for `(app_id, role_id)`, rebuilding through
      # the block when the entry is missing, generation-stale, or past the
      # staleness bound. The block runs outside the lock: concurrent misses
      # both rebuild, and the store keeps the newer generation. The block
      # owns its database access — the route builds on the primary, so a
      # rebuild can never cache a payload read from a lagging replica.
      def self.fetch(app_id : String, role_id : String, & : -> Entry) : Entry
        key = {app_id, role_id}
        @@mutex.synchronize do
          if entry = @@store[key]?
            fresh = entry.generation >= @@generation && !Util::CacheFreshness.expired?(entry.built_at)
            return entry if fresh
            @@store.delete(key)
          end
        end

        entry = yield

        @@mutex.synchronize do
          existing = @@store[key]?
          # A concurrent rebuild may have stored an entry built from a newer
          # generation; never step backwards over it.
          @@store[key] = entry if existing.nil? || existing.generation <= entry.generation
        end
        entry
      end

      # Builds one entry from the database: the app row, the role content,
      # the gate, the effective scope, and the serialized payload. A refused
      # caller (missing app or role, non-active app, unusable role, empty
      # effective scope, empty cross-section) builds a non-usable entry —
      # the route answers the non-disclosing 404.
      def self.build_entry(db : DB::Connection, app_id : String, role_id : String) : Entry
        generation = @@mutex.synchronize { @@generation }
        body = build_body(db, app_id, role_id)
        if body
          Entry.new(
            body: body,
            etag: Digest::SHA256.hexdigest(body)[0, 32],
            usable: true,
            generation: generation,
            built_at: Util::CacheFreshness.now,
          )
        else
          Entry.new(body: "", etag: "", usable: false, generation: generation, built_at: Util::CacheFreshness.now)
        end
      end

      # Drops every entry of one app. Called by the `AppCache` subscriber on
      # every `fanout:app.App:*` message — any mutation (create, update,
      # delete) may have changed the grants or the status.
      #
      # The bump matters when a build is in flight: the build read its
      # generation at start, so an eviction without a bump lets it store a
      # body built from the old app content under the still-current
      # generation — fresh until the staleness timeout. Bumping the global
      # generation marks that entry stale for its next read. The cost is a
      # full rebuild fan-out, and app mutations are rare events.
      def self.invalidate_app(app_id : String) : Nil
        @@mutex.synchronize do
          @@store.select! { |(id, _), _| id != app_id }
          @@generation += 1
        end
        Log.debug { "Evicted discovery cache entries for app #{app_id}" }
      end

      # Drops every entry of one role. Called by the `RoleCache` subscriber
      # on every `fanout:iam.Roles:*` message — the role id in the channel
      # is the qualified projection id, the same form the cache keys on.
      # Bumps the generation for the same in-flight-build reason as
      # `invalidate_app`.
      def self.invalidate_role(role_id : String) : Nil
        @@mutex.synchronize do
          @@store.select! { |(_, rid), _| rid != role_id }
          @@generation += 1
        end
        Log.debug { "Evicted discovery cache entries for role #{role_id}" }
      end

      # Bumps the global generation. Called by the `DoctypeCache` subscriber
      # on `fanout:core.DocType:*` and `fanout:core.Domain:*` — a definition
      # change or a domain publish can change any entry, so the bump is
      # global and every older entry goes stale on its next read.
      def self.bump_generation : Nil
        @@mutex.synchronize do
          @@generation += 1
        end
        Log.debug { "Discovery cache generation bumped to #{current_generation}" }
      end

      # The live generation — entries at or above it are fresh.
      def self.current_generation : Int64
        @@mutex.synchronize { @@generation }
      end

      # Clears the store and resets the generation. Spec helper only — the
      # suite truncates projections per example, so a warmed entry from an
      # earlier example must never survive.
      def self.reset : Nil
        @@mutex.synchronize do
          @@store.clear
          @@generation = 0
        end
      end

      # Number of stored entries. Spec helper — asserts the bound and the
      # eviction fan-out.
      def self.size : Int32
        @@mutex.synchronize { @@store.size }
      end

      # ── Internals ───────────────────────────────────────────────────────

      # Builds the serialized payload, or `nil` when the caller is refused.
      # The gate order mirrors the route's algorithm: app row (with status),
      # role content, usability, non-empty scope, then the build.
      private def self.build_body(db : DB::Connection, app_id : String, role_id : String) : String?
        app_content = fetch_app_content(db, app_id)
        return nil unless app_content
        return nil unless app_content.as_h["status"]?.try(&.as_s?) == "active"

        role_content = IAM::Helpers.find_role_content(db, role_id)
        return nil unless role_content

        begin
          role = RBAC::ActiveRole.from_projection_content(role_content)
          app_scope = RBAC::AppScope.from_content(app_id, app_content)
          return nil unless RBAC::GrantResolver.role_usable?(app_scope, role)

          effective = RBAC::GrantResolver.resolve(app_scope, role)
          return nil if effective.empty?

          payload = App::Discovery.build(db, effective, role, app_id, app_content)
          # An empty cross-section fails closed, the same as an empty
          # effective scope: when the carve-out fold removes every granted
          # action (or no definition survives), the app has nothing to
          # discover for this role — the plan's empty-scope 404.
          return nil if payload["doctypes"].as_h.empty?

          payload.to_json
        rescue e : ArgumentError
          # A corrupt grant or role payload fails closed — the same
          # non-usable answer as a missing row, never a crash. Logged at
          # warn so an operator can tell broken data apart from an app the
          # role simply cannot open.
          Log.warn { "Discovery build for app #{app_id} / #{role_id} failed closed: #{e.message}" }
          nil
        end
      end

      private def self.fetch_app_content(db : DB::Connection, app_id : String) : JSON::Any?
        db.query_one?(
          "SELECT content FROM projections WHERE id = $1 AND domain = 'app' AND doc_type = 'App' AND deleted_at IS NULL",
          app_id,
          as: JSON::Any,
        )
      end
    end
  end
end
