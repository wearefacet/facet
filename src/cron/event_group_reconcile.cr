# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "redis"
require "../config"
require "../database"
require "../replication/manager"
require "../hooks/manager"
require "./event_lag_check"

module Facet
  module Cron
    # Reclaims stale consumer groups from the Redis event streams.
    #
    # A consumer group outlives its owner. A domain is deleted (a draft is
    # dropped, a test domain is removed, a dev database is reset while the
    # Redis keyspace survives) and its `cg:repl:` / `cg:hooks:` groups stay
    # behind; a grant or a hook disappears and its group stops being read on
    # the source streams. An orphaned group pins its stream at its position
    # — `Cron::EventTrim` holds the trim there and warns once a pass while
    # unread entries wait above it.
    #
    # One pass recomputes the group set the running system would create
    # today and destroys the rest:
    #
    # | Group shape                   | Kept while                                                    |
    # |-------------------------------|---------------------------------------------------------------|
    # | `cg:repl:{domain}`            | a live replication (consumer, source) pair covers the stream's doctype |
    # | `cg:hooks:{domain}`           | a live hooks (owner, source) pair covers the stream's doctype |
    # | `cg:sidecar:*`, `cg:webhooks:*` | always — subsystem-owned names, one per process |
    # | any other `cg:*`              | always — an unknown shape is never destroyed |
    # | bare `{domain}`               | a published, non-deleted `core.Domain` row carries that name |
    #
    # Destruction converges by the delivery contract: the subscriber whose
    # channel set still lists a destroyed group answers `NOGROUP` (a logged,
    # swallowed empty read — see `doc/backend/event.md` → Missing groups are
    # loud) and its channel provider drops the channel on the next poll. A
    # group recreated later starts at the manager's `group_start_id` —
    # replication replays the retained stream and its handler is convergent;
    # hooks and webhooks start at `$`. The reconcilers
    # (`Cron::SidecarReconcile`, `Cron::WebhookReconcile`) repair what a
    # skipped entry would have done.
    #
    # A subsystem whose manager is not installed (CLI context, tests) is
    # "unknown" — the pass keeps that subsystem's groups instead of guessing.
    #
    # Cadence: `event.group_reconcile_cron` (default hourly). The pass is
    # idempotent and logs one structured line per destroyed group.
    class EventGroupReconcile
      Log = ::Log.for("facet.cron.event_group_reconcile")

      # Subsystem-owned group-name prefixes. One name per process, owned by
      # the subsystem itself — not by any domain's existence. Kept wherever
      # found.
      SYSTEM_GROUP_PREFIXES = ["cg:sidecar:", "cg:webhooks:"]

      # The expected group set, gathered once per pass.
      #
      # `repl_pairs` / `hooks_pairs` carry the `(domain, resource_type)`
      # pairs the subsystem subscribes today; `nil` — the subsystem's
      # manager is absent — means "unknown", and the pass keeps that
      # subsystem's groups. `domains` carries the published, non-deleted
      # `core.Domain` names for the bare-group rule.
      record Expected,
        repl_pairs : Set(Tuple(String, String))?,
        hooks_pairs : Set(Tuple(String, String))?,
        domains : Set(String)

      # One destroyed group — the structured log payload. `reason` states
      # why the group no longer belongs.
      record Destroyed, stream : String, group : String, reason : String

      record Result, destroyed : Array(Destroyed)

      # Runs one pass against the configured Redis. Builds a client per
      # pass — the cadence is hours, so a per-pass connection is cheap and
      # keeps the task off the managers' pooled clients.
      def self.call : Nil
        config = Facet::Config.instance.event
        redis = ::Redis::Client.new(URI.parse(config.url))
        begin
          result = reconcile(redis, gather_expected)
          result.destroyed.each do |gone|
            Log.info { "Destroyed stale consumer group: stream=#{gone.stream} group=#{gone.group} (#{gone.reason})" }
          end
          Log.debug { "Group reconcile pass: #{result.destroyed.size} group(s) destroyed" }
        ensure
          redis.close
        end
      rescue ex : Exception
        # The scheduler logs and reschedules; re-raise so the task's own
        # span attributes reflect the failure if telemetry is wired.
        Log.error { "Event group reconcile failed: #{ex.message}" }
        raise ex
      end

      # Gathers the expected group set: the replication and hooks
      # subscription pairs from the installed managers (a registry read
      # rebuilds it lazily when stale), and the published domain names from
      # the `core.Domain` projections.
      def self.gather_expected : Expected
        Expected.new(
          repl_pairs: replication_pairs,
          hooks_pairs: hooks_pairs,
          domains: live_domains,
        )
      end

      # One pass: for each stream key, destroys every consumer group the
      # expected set does not cover. Public (and client-injectable) so
      # specs drive the pass against a real Redis.
      def self.reconcile(redis : ::Redis::Client, expected : Expected) : Result
        destroyed = [] of Destroyed

        keys_reply = redis.keys("#{EventLagCheck::STREAM_KEY_PREFIX}*")
        return Result.new(destroyed) unless keys_reply.is_a?(Array)

        keys_reply.each do |key|
          stream = key.to_s
          resource_type = resource_type_of(stream)
          next if resource_type.nil?

          groups_reply = redis.xinfo_groups(stream)
          next unless groups_reply.is_a?(Array)

          groups_reply.each do |entry|
            name, _lag, _last_delivered = EventLagCheck.parse_group(entry)
            group_name = name
            next if group_name.nil?
            reason = stale_reason(group_name, resource_type, expected)
            next if reason.nil?
            begin
              redis.xgroup_destroy(stream, group_name)
            rescue e : ::Redis::Error
              # The group vanished between XINFO GROUPS and the destroy (a
              # concurrent pass, a flushed keyspace) — done either way.
              Log.debug { "Group reconcile: destroy skipped for #{stream}/#{group_name}: #{e.message}" }
              next
            end
            destroyed << Destroyed.new(stream: stream, group: group_name, reason: reason)
          end
        rescue e : ::Redis::Error
          # A key can vanish between KEYS and XINFO GROUPS, or not be a
          # stream — the pass moves on.
          Log.debug { "Group reconcile: skipped #{stream}: #{e.message}" }
        end

        Result.new(destroyed)
      end

      # ── Private ────────────────────────────────────────────────────────

      # The replication manager's `(consuming domain, source resource type)`
      # pairs — the same set `register_subscriptions` installs. `nil` when
      # the manager is not installed.
      private def self.replication_pairs : Set(Tuple(String, String))?
        manager = Facet::Replication::Manager.instance
        return nil if manager.nil?
        manager.subscription_pairs.to_set
      end

      # The hooks manager's `(owning domain, source resource type)` pairs —
      # the same set `register_subscriptions` installs. `nil` when the
      # manager is not installed.
      private def self.hooks_pairs : Set(Tuple(String, String))?
        manager = Facet::Hooks::Manager.instance
        return nil if manager.nil?
        manager.subscription_pairs.to_set
      end

      # The published domain names — every non-deleted, non-draft
      # `core.Domain` projection (the same cut the hooks and replication
      # registries build from). A live draft owns no groups of its own, so
      # it is not a bare-group keeper either.
      private def self.live_domains : Set(String)
        sql = <<-SQL
          SELECT id FROM projections
          WHERE domain = 'core' AND doc_type = 'Domain' AND deleted_at IS NULL
            AND (content->>'draft' IS NULL OR content->>'draft' != 'true')
        SQL
        domains = Set(String).new
        Database.with_db(:read_only) do |db|
          db.query_each(sql) do |rs|
            domains << rs.read(String)
          end
        end
        domains
      end

      # Why the group no longer belongs on the stream, or `nil` to keep it.
      private def self.stale_reason(group : String, resource_type : String, expected : Expected) : String?
        return nil if SYSTEM_GROUP_PREFIXES.any? { |prefix| group.starts_with?(prefix) }

        if group.starts_with?("cg:repl:")
          consumer = group.lchop("cg:repl:")
          pairs = expected.repl_pairs
          return nil if pairs.nil? || pairs.includes?({consumer, resource_type})
          return "no live replication binding consumes '#{resource_type}' for '#{consumer}'"
        end

        if group.starts_with?("cg:hooks:")
          owner = group.lchop("cg:hooks:")
          pairs = expected.hooks_pairs
          return nil if pairs.nil? || pairs.includes?({owner, resource_type})
          return "no live hook subscribes owner '#{owner}' to '#{resource_type}'"
        end

        # An unrecognized `cg:*` shape is never destroyed — a future
        # subsystem's naming must not be guessed at.
        return nil if group.starts_with?("cg:")

        return nil if expected.domains.includes?(group)
        "'#{group}' is not a published domain"
      end

      # The `FACET:RESOURCE:{domain}:{doctype}` body of a stream key,
      # without the `$partition` suffix. `nil` for a key without the
      # expected shape — the pass leaves unknown keys alone.
      private def self.resource_type_of(stream : String) : String?
        prefix = EventLagCheck::STREAM_KEY_PREFIX
        return nil unless stream.starts_with?(prefix)
        head, sep, _tail = stream[prefix.size..].partition('$')
        return nil if sep.empty? || head.empty?
        head
      end
    end
  end
end
