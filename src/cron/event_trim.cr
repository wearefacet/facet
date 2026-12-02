# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "redis"
require "../config"
require "./event_lag_check"

module Facet
  module Cron
    # Time-based eviction for the Redis event streams.
    #
    # Stream entry IDs are millisecond timestamps, so
    # `XTRIM <key> MINID ~ <now - retention>` is exactly "evict older than
    # T". This task runs on a short cadence (`event.trim_cron`, default
    # every minute) so a stream holds `rate * retention` entries in steady
    # state — bounded by time, not by count. `maxlen` stays as the burst
    # cap: a publication spike inside the window still cannot exceed it.
    #
    # `MINID` is the exact form (no `~`): it deletes every entry older than
    # the boundary. The approximate form trims in whole macro-nodes and
    # leaves a small stream (a single node) untouched — so a quiet stream
    # would never be trimmed, and the time bound would not hold. Exact
    # `XTRIM MINID` finds the cutoff and deletes a contiguous range, which
    # is what makes the window a hard floor.
    #
    # `retention_seconds <= 0` disables the trim before any Redis call, so
    # an explicit `0` leaves `maxlen` as the only bound.
    class EventTrim
      Log = ::Log.for("facet.cron.event_trim")

      # Runs one trim pass against the configured Redis. Builds a client per
      # pass — the cadence is minutes, so a per-pass connection is cheap and
      # keeps the task off the managers' pooled clients.
      def self.call : Nil
        config = Facet::Config.instance.event
        return if config.retention_seconds <= 0

        min_id = min_id_for(Time.utc, config.retention_seconds)
        redis = ::Redis::Client.new(URI.parse(config.url))
        begin
          trimmed = trim(redis, min_id: min_id)
          Log.debug { "Event trim pass: #{trimmed} key(s) trimmed to minid #{min_id}" }
        ensure
          redis.close
        end
      rescue ex : Exception
        # The scheduler logs and reschedules; re-raise so the task's own
        # span attributes reflect the failure if telemetry is wired.
        Log.error { "Event trim failed: #{ex.message}" }
        raise ex
      end

      # The `MINID` boundary for *now* and *retention_seconds*: an entry ID
      # of the form `<ms>-0`, computed once per pass so every stream is
      # trimmed against the same instant.
      def self.min_id_for(now : Time, retention_seconds : Int64) : String
        "#{now.to_unix_ms - retention_seconds * 1000}-0"
      end

      # One pass: `XTRIM MINID ~ <min_id>` on every stream key. Returns the
      # number of keys visited. Public (and client-injectable) so specs
      # drive the pass against a real Redis.
      def self.trim(redis : ::Redis::Client, min_id : String) : Int32
        keys_reply = redis.keys("#{EventLagCheck::STREAM_KEY_PREFIX}*")
        return 0 unless keys_reply.is_a?(Array)

        count = 0
        keys_reply.each do |key|
          stream = key.to_s
          # Exact trim: `XTRIM <key> MINID <id>` (no `~` token). The
          # client helper always emits a two-token strategy pair, so the
          # exact form goes through the raw command.
          redis.run({"XTRIM", stream, "MINID", min_id})
          count += 1
        rescue e : ::Redis::Error
          # A key can vanish between KEYS and XTRIM (the keyspace is
          # flushed) or not be a stream — the pass moves on.
          Log.debug { "Event trim: skipped #{stream}: #{e.message}" }
        end
        count
      end
    end
  end
end
