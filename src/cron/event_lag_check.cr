# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "atomic"
require "redis"
require "../config"

module Facet
  module Cron
    # Consumer-lag probe for the Redis event streams.
    #
    # Event streams are capped by `XADD maxlen ~` (an approximate cap:
    # entries are never deleted after delivery, so every stream sits at
    # its cap in steady state — the cap is a Redis memory bound as much as
    # a retention horizon). A consumer group loses entries to trim only
    # when it falls more than `maxlen` entries behind on one shard; the
    # realistic causes are a dead consumer fiber or a down instance —
    # operating faults, not sizing faults. A client-side `XADD` cannot
    # observe trims, so **lag is the observable precursor**: this task
    # reads every group's `XINFO GROUPS` `lag` and warns before a slow
    # group reaches the trim point.
    #
    # Threshold semantics: a warn means "trim loss is approaching", not
    # "loss happened". The pass is read-only (`KEYS`, `XINFO GROUPS`) and
    # adds no write on the publish path.
    #
    # Two bounds drive the warn. A stream is capped by `maxlen` (a count)
    # and by `event.retention_seconds` (a time window, enforced by
    # `Cron::EventTrim`). A group can therefore approach trim loss by
    # falling too far behind in *entries* (`lag > lag_warn_entries`) or in
    # *time* (its `last-delivered-id` older than 80% of the retention
    # window). The age check is the one that matches the time bound; the
    # count check keeps the burst cap covered.
    #
    # Both bounds need pending work. A caught-up group (`lag == 0`) has
    # nothing at trim risk, so it never warns: its `last-delivered-id` sits
    # at the newest entry, and on a stream quiet past the window the trim
    # holds that entry forever — the computed age grows without bound while
    # the risk stays nil.
    class EventLagCheck
      Log = ::Log.for("facet.cron.event_lag_check")

      # Stream keys carry this prefix (see `Event::Manager#publish_resource_event`).
      STREAM_KEY_PREFIX = "FACET:RESOURCE:"

      # One group over a warn threshold — the structured warn payload.
      # `age_seconds` is nil when the group's `last-delivered-id` could not
      # be read (or the stream is empty); `over_age` records whether the
      # age check (not the count check) raised the warn.
      record LagWarn,
        stream : String,
        group : String?,
        lag : Int64,
        warn_entries : Int64,
        maxlen : Int64,
        age_seconds : Int64?,
        retention_seconds : Int64,
        over_age : Bool

      @@max_lag = Atomic(Int64).new(0)

      # The maximum group lag observed by the last pass — the gauge exposed
      # on `GET /Healthcheck` next to `event_loss`. Zero until a pass ran.
      def self.max_lag : Int64
        @@max_lag.get
      end

      # Resets the gauge. Spec support only.
      def self.reset_gauge : Nil
        @@max_lag.set(0)
      end

      # Runs one pass against the configured Redis: reads the over-threshold
      # groups and logs one structured warn per group. Builds a client per
      # pass — the cadence is minutes, so a per-pass connection is cheap
      # and keeps the task off the managers' pooled clients.
      def self.call : Nil
        config = Facet::Config.instance.event
        redis = ::Redis::Client.new(URI.parse(config.url))
        begin
          scan(
            redis,
            warn_entries: config.lag_warn_entries,
            maxlen: config.maxlen,
            retention_seconds: config.retention_seconds,
          ).each do |warn|
            Log.warn do
              "Consumer-group lag approaching trim loss: stream=#{warn.stream} " \
              "group=#{warn.group || "?"} lag=#{warn.lag} " \
              "threshold=#{warn.warn_entries} maxlen=#{warn.maxlen} " \
              "age=#{warn.age_seconds || "?"}s retention=#{warn.retention_seconds}s " \
              "reason=#{warn.over_age ? "age" : "count"}"
            end
          end
        ensure
          redis.close
        end
      rescue ex : Exception
        # The scheduler logs and reschedules; re-raise so the task's own
        # span attributes reflect the failure if telemetry is wired.
        Log.error { "Event lag check failed: #{ex.message}" }
        raise ex
      end

      # One pass: discovers stream keys, reads each group's lag and age,
      # records the pass's max lag as the gauge, and returns every group
      # over a threshold. Public (and client-injectable) so specs drive the
      # pass against stubbed `keys` / `xinfo_groups` replies. A
      # `retention_seconds` of 0 disables the age check — every existing
      # count-only caller keeps its behaviour.
      def self.scan(
        redis : ::Redis::Client,
        warn_entries : Int64,
        maxlen : Int64,
        retention_seconds : Int64 = 0_i64,
      ) : Array(LagWarn)
        warns = [] of LagWarn
        max_lag = 0_i64
        age_threshold = retention_seconds > 0 ? (retention_seconds * 8) // 10 : 0_i64
        now_ms = Time.utc.to_unix_ms

        keys_reply = redis.keys("#{STREAM_KEY_PREFIX}*")
        return warns unless keys_reply.is_a?(Array)

        keys_reply.each do |key|
          stream = key.to_s
          groups_reply = redis.xinfo_groups(stream)
          next unless groups_reply.is_a?(Array)

          groups_reply.each do |group|
            name, lag, last_delivered = parse_group(group)
            next if lag.nil?

            max_lag = {max_lag, lag}.max
            age = age_seconds(now_ms, last_delivered)
            over_count = lag > warn_entries
            # Both bounds need pending work: a caught-up group risks nothing
            # at trim, however old its last-delivered-id reads.
            over_age = retention_seconds > 0 && lag > 0 && !age.nil? && age > age_threshold
            next unless over_count || over_age

            warns << LagWarn.new(
              stream: stream,
              group: name,
              lag: lag,
              warn_entries: warn_entries,
              maxlen: maxlen,
              age_seconds: age,
              retention_seconds: retention_seconds,
              over_age: over_age && !over_count,
            )
          end
        rescue e : ::Redis::Error
          # A key can vanish between KEYS and XINFO GROUPS (a stream is
          # trimmed to nothing, or the keyspace is flushed) — the pass is
          # read-only, so the miss is logged and the scan moves on.
          Log.debug { "Event lag check: no groups for key #{stream}: #{e.message}" }
        end

        @@max_lag.set(max_lag)
        warns
      end

      # A group's age in seconds: now minus its `last-delivered-id`. nil
      # when either side is unknown, or when the group has never delivered
      # (`last-delivered-id` of `0-0`, the boot state of every group created
      # with `$` on an empty stream). A never-delivered group has nothing
      # pending, so its age is meaningless — treating `0-0` as epoch would
      # fabricate a ~57-year age and warn on every healthy idle stack.
      private def self.age_seconds(now_ms : Int64, last_delivered : String?) : Int64?
        return nil if last_delivered.nil?
        ms = id_ms(last_delivered)
        return nil if ms.nil? || ms == 0
        {((now_ms - ms) // 1000), 0_i64}.max
      end

      # The millisecond component of a stream entry id (`<ms>-<seq>`).
      def self.id_ms(id : String) : Int64?
        id.partition('-')[0].to_i64?
      end

      # Parses one `XINFO GROUPS` entry: a flat array of alternating field /
      # value pairs (`name`, `consumers`, `pending`, `last-delivered-id`,
      # `entries-read`, `lag`). Returns the group name, its `lag`, and its
      # `last-delivered-id` — nil `lag` means "not yet computable" and
      # parses as nil. Public so `Cron::EventTrim` reads the same reply
      # shape without duplicating the parser.
      def self.parse_group(entry) : {String?, Int64?, String?}
        return {nil, nil, nil} unless entry.is_a?(Array)

        name = nil
        lag = nil
        last_delivered = nil
        entry.each_slice(2) do |pair|
          next if pair.size != 2
          field = pair[0].to_s
          value = pair[1].to_s
          case field
          when "name"              then name = value
          when "lag"               then lag = value.to_i64?
          when "last-delivered-id" then last_delivered = value
          else
            # unrelated field — skip
          end
        end
        {name, lag, last_delivered}
      end
    end
  end
end
