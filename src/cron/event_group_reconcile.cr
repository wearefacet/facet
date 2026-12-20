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
    # The registry names the candidates; Redis has the final say. A group is
    # destroyed only when its consumers have all been idle past
    # `event.group_reconcile_idle_s` — a live subscriber reads in a constant
    # loop, so its consumer's `idle` stays low, while a real orphan's keeps
    # growing. A stale registry on one instance therefore cannot kill a group
    # another instance is still reading. A group with no consumers yet is
    # kept. Remove it manually only after its owner confirms that the group
    # is orphaned; this pass never destroys a group with no consumers.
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
      #
      # `idle_threshold_ms` is the consumer-idle floor: a candidate group is
      # destroyed only when every consumer has been idle at least this long.
      # Defaults to `event.group_reconcile_idle_s`.
      def self.reconcile(
        redis : ::Redis::Client,
        expected : Expected,
        idle_threshold_ms : Int64 = default_idle_threshold_ms,
      ) : Result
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
            # The registry names the candidate; Redis confirms it. A live
            # subscriber reads in a constant loop, so its consumer's `idle`
            # stays low; a real orphan's keeps growing. A stale registry on
            # one instance cannot kill a group another instance reads.
            next if recently_read?(redis, stream, group_name, idle_threshold_ms)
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

      # The consumer-idle floor (ms) from config — `event.group_reconcile_idle_s`
      # in seconds, default 3600 (the hourly cron cadence).
      private def self.default_idle_threshold_ms : Int64
        Facet::Config.instance.event.group_reconcile_idle_s * 1000
      end

      # True when the group shows signs of life: at least one consumer has
      # read within the threshold, or the group has no consumers yet
      # (created, not read). A destroy is only safe on a group nobody reads —
      # the registry names the candidate, Redis confirms it. When in doubt
      # (an unreadable reply, a missing `idle` field, no consumers) it keeps
      # the group.
      private def self.recently_read?(
        redis : ::Redis::Client,
        stream : String,
        group : String,
        threshold_ms : Int64,
      ) : Bool
        reply = redis.xinfo_consumers(stream, group)
        return true unless reply.is_a?(Array)
        return true if reply.empty?
        reply.any? do |entry|
          idle = parse_consumer_idle(entry)
          idle.nil? || idle < threshold_ms
        end
      rescue ::Redis::Error
        true # can't tell → keep
      end

      # The `idle` field (ms since the consumer's last read attempt) from one
      # `XINFO CONSUMERS` entry, or nil when the reply shape is unexpected.
      # `idle` counts empty reads too, so an idle subscriber on a quiet
      # stream still reads as alive — unlike Redis 7.2+'s `inactive`, which
      # only counts successful reads.
      private def self.parse_consumer_idle(entry) : Int64?
        return nil unless entry.is_a?(Array)
        entry.each_slice(2) do |pair|
          return pair[1].to_s.to_i64? if pair.size == 2 && pair[0].to_s == "idle"
        end
        nil
      end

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
