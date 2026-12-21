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
    # Event streams use time-based trimming (`Cron::EventTrim`) and an
    # approximate `maxlen` burst cap. The trim protects unread entries at
    # consumer-group positions. A client-side `XADD` cannot observe trims, so
    # **lag is the observable precursor**: this task reads every group's
    # `XINFO GROUPS` `lag` and warns before a slow group reaches either bound.
    #
    # Threshold semantics: a warn means "trim loss is approaching", not
    # "loss happened". The pass is read-only (`KEYS`, `XINFO GROUPS`,
    # `XRANGE`) and adds no write on the publish path.
    #
    # Two bounds drive the warn. A stream is capped by `maxlen` (a count)
    # and by its resource or registered generic retention window (enforced by
    # `Cron::EventTrim`). A group can therefore approach trim loss by
    # falling too far behind in *entries* (`lag > lag_warn_entries`) or in
    # *time* (its `last-delivered-id` older than 80% of the retention
    # window). For a `0-0` group with unread entries, the age comes from the
    # oldest stream entry instead. The count check keeps the burst cap covered.
    #
    # Redis returns a nil `lag` when its `entries-read` counter is not
    # available (for example after `XDEL` above the group position). The pass
    # then counts the entries above `last-delivered-id` with a bounded
    # `XRANGE` reply, capped at `warn_entries + 1`, so unread work stays
    # covered and a caught-up group with no unread entry stays silent.
    #
    # Both bounds need pending work. A caught-up group (`lag == 0`, or an
    # unknown-lag group with no unread entry) has nothing at trim risk, so it
    # never warns. This includes an empty `0-0` group and a nonzero group on
    # a quiet stream.
    class EventLagCheck
      Log = ::Log.for("facet.cron.event_lag_check")

      # Stream keys carry this prefix (see `Event::Manager#publish_resource_event`).
      STREAM_KEY_PREFIX = "FACET:RESOURCE:"

      # One group over a warn threshold — the structured warn payload.
      # `lag` is the `XINFO GROUPS` lag, or — when Redis returns nil — the
      # observed count of entries above `last-delivered-id`, capped at
      # `warn_entries + 1`. `age_seconds` uses the group's
      # `last-delivered-id`, or the oldest stream entry for a `0-0` group
      # with unread entries. It is nil when no entry age is available.
      # `over_age` records whether the age check (not the count check) raised
      # the warn.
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
      # An unknown-lag group contributes its observed unread count (capped at
      # `warn_entries + 1`), so unread work never reads as zero.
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
            generic_streams: config.generic_streams,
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

      # One pass: reads groups on managed resource streams and configured
      # generic streams, records the pass's max lag as the gauge, and returns
      # every group over a threshold. Unconfigured keys outside the resource
      # prefix are never visited. Specs can inject a client and time. A
      # `retention_seconds` of 0 disables the resource-stream age check; each
      # generic entry still uses its own positive window.
      def self.scan(
        redis : ::Redis::Client,
        warn_entries : Int64,
        maxlen : Int64,
        retention_seconds : Int64 = 0_i64,
        generic_streams : Array(Event::GenericStreamConfig) = [] of Event::GenericStreamConfig,
        now : Time = Time.utc,
      ) : Array(LagWarn)
        warns = [] of LagWarn
        max_lag = 0_i64
        now_ms = now.to_unix_ms
        unread_limit = {warn_entries + 1, 1_i64}.max

        registrations = {} of String => Int64
        generic_streams.each do |stream|
          registrations[stream.channel] = stream.retention_seconds
        end

        stream_retentions = {} of String => Int64
        keys_reply = redis.keys("#{STREAM_KEY_PREFIX}*")
        if keys_reply.is_a?(Array)
          keys_reply.each do |key|
            stream = key.to_s
            stream_retentions[stream] = registrations[stream]? || retention_seconds
          end
        end
        registrations.each do |stream, stream_retention|
          stream_retentions[stream] = stream_retention
        end

        stream_retentions.each do |stream, stream_retention|
          age_threshold = stream_retention > 0 ? (stream_retention * 8) // 10 : 0_i64
          groups_reply = redis.xinfo_groups(stream)
          next unless groups_reply.is_a?(Array)

          groups_reply.each do |group|
            lag, warn = inspect_group(
              redis, stream, group, now_ms, age_threshold,
              warn_entries, maxlen, stream_retention, unread_limit
            )
            max_lag = {max_lag, lag}.max
            warns << warn if warn
          end
        rescue e : ::Redis::Error
          # A configured key can vanish before XINFO GROUPS, or name a
          # non-stream key. The read-only pass logs the miss and moves on.
          Log.debug { "Event lag check: no groups for key #{stream}: #{e.message}" }
        end

        @@max_lag.set(max_lag)
        warns
      end

      # Resolves one group's observed lag and builds its warn when it is
      # over a threshold. Returns `{0, nil}` when the group cannot be read.
      private def self.inspect_group(
        redis : ::Redis::Client,
        stream : String,
        group,
        now_ms : Int64,
        age_threshold : Int64,
        warn_entries : Int64,
        maxlen : Int64,
        retention_seconds : Int64,
        unread_limit : Int64,
      ) : {Int64, LagWarn?}
        name, parsed_lag, last_delivered = parse_group(group)
        lag = resolve_lag(redis, stream, parsed_lag, last_delivered, unread_limit)
        return {0_i64, nil} if lag.nil?

        age = group_age_seconds(redis, stream, now_ms, last_delivered, lag, retention_seconds)
        over_count = lag > warn_entries
        # Both bounds need pending work: a caught-up group risks nothing
        # at trim, however old its last-delivered-id reads.
        over_age = retention_seconds > 0 && lag > 0 && !age.nil? && age > age_threshold
        return {lag, nil} unless over_count || over_age

        warn = LagWarn.new(
          stream: stream,
          group: name,
          lag: lag,
          warn_entries: warn_entries,
          maxlen: maxlen,
          age_seconds: age,
          retention_seconds: retention_seconds,
          over_age: over_age && !over_count,
        )
        {lag, warn}
      end

      # Redis cannot compute `lag` without its entries-read counter (for
      # example after XDEL above the group position). Count the entries above
      # last-delivered-id to keep unread work visible. A nil last-delivered-id
      # cannot be inspected.
      private def self.resolve_lag(
        redis : ::Redis::Client,
        stream : String,
        parsed_lag : Int64?,
        last_delivered : String?,
        unread_limit : Int64,
      ) : Int64?
        return parsed_lag unless parsed_lag.nil?
        return nil if last_delivered.nil?
        unread_count(redis, stream, last_delivered, unread_limit)
      end

      private def self.group_age_seconds(
        redis : ::Redis::Client,
        stream : String,
        now_ms : Int64,
        last_delivered : String?,
        lag : Int64,
        retention_seconds : Int64,
      ) : Int64?
        return age_seconds(now_ms, last_delivered) if retention_seconds <= 0
        if last_delivered == "0-0" && lag > 0
          return age_from_ms(now_ms, oldest_entry_ms(redis, stream))
        end
        age_seconds(now_ms, last_delivered)
      end

      # A nonzero group's age in seconds: now minus its `last-delivered-id`.
      # A `0-0` ID has no age of its own. The caller uses the oldest stream
      # entry when that group has unread entries, and stays silent when the
      # group is empty and caught up. This prevents an epoch-sized age.
      private def self.age_seconds(now_ms : Int64, last_delivered : String?) : Int64?
        return nil if last_delivered.nil? || last_delivered == "0-0"
        age_from_ms(now_ms, id_ms(last_delivered))
      end

      # Age in seconds for a millisecond timestamp. Nil when the timestamp is
      # nil or 0 — the `0-0` sentinel or an untimestamped id — so callers
      # never compute an epoch-sized age. Public so `Cron::EventTrim` shares
      # the same guard.
      def self.age_from_ms(now_ms : Int64, entry_ms : Int64?) : Int64?
        return nil if entry_ms.nil? || entry_ms == 0
        {((now_ms - entry_ms) // 1000), 0_i64}.max
      end

      # Counts stream entries above a group's `last-delivered-id`, capped at
      # `limit`. Used when Redis returns a nil `lag`. The exclusive range
      # `(<id>` skips the last delivered entry. An empty reply means no unread
      # entry; a reply at the cap means at least `limit` entries wait.
      def self.unread_count(
        redis : ::Redis::Client,
        stream : String,
        last_delivered : String,
        limit : Int64,
      ) : Int64
        count = {limit, 1_i64}.max
        reply = redis.run({
          "XRANGE", stream, "(#{last_delivered}", "+", "COUNT", count.to_s,
        })
        reply.is_a?(Array) ? reply.size.to_i64 : 0_i64
      end

      # The millisecond timestamp of the oldest stream entry. One raw
      # `XRANGE ... COUNT 1` read keeps this check bounded. Nil means that
      # the stream is empty, the reply has no entry ID, or the entry has no
      # usable timestamp (millisecond 0).
      def self.oldest_entry_ms(redis : ::Redis::Client, stream : String) : Int64?
        reply = redis.run({"XRANGE", stream, "-", "+", "COUNT", "1"})
        return nil unless reply.is_a?(Array)
        entry = reply[0]?
        return nil unless entry.is_a?(Array)
        entry_id = entry[0]?
        return nil if entry_id.nil?
        id_ms(entry_id.to_s)
      end

      # The millisecond timestamp of a stream entry id (`<ms>-<seq>`). Nil
      # for an unparsable id or millisecond 0 (no usable timestamp), matching
      # `age_from_ms` so callers never compute an epoch-sized age.
      def self.id_ms(id : String) : Int64?
        ms = id.partition('-')[0].to_i64?
        return nil if ms.nil? || ms == 0
        ms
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
