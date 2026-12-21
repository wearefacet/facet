# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Event
    # Deployment configuration for one generic Redis stream.
    struct GenericStreamConfig
      getter channel : String
      getter retention_seconds : Int64

      def initialize(@channel : String, @retention_seconds : Int64)
        if channel.strip.empty?
          raise ArgumentError.new("event.generic_streams channel must not be blank")
        end
        if retention_seconds <= 0
          raise ArgumentError.new("event.generic_streams retention_seconds must be greater than zero")
        end
      end

      def self.from_yaml(raw : YAML::Any) : self
        channel = raw["channel"]?.try(&.as_s)
        if channel.nil?
          raise ArgumentError.new("event.generic_streams channel is required")
        end

        retention_seconds = raw["retention_seconds"]?.try(&.as_i64)
        if retention_seconds.nil?
          raise ArgumentError.new("event.generic_streams retention_seconds is required")
        end

        new(channel, retention_seconds)
      end

      def self.list_from_yaml(raw : YAML::Any?) : Array(GenericStreamConfig)
        return [] of GenericStreamConfig if raw.nil? || raw.raw.nil?
        raw.as_a.map { |entry| from_yaml(entry) }
      end
    end

    # Configuration for the Event system.
    #
    # Loaded from the `event:` section of `config.{env}.yml`.
    struct Config
      # Redis connection URL (e.g. "redis://localhost:6379/0").
      getter url : String

      # Number of partitions (shards) per stream. Default 16, max 32.
      getter partitions : Int32

      # Maximum stream length (approximate) — the burst cap. Older entries
      # are removed. With `retention_seconds` this is the second bound: a
      # publication spike inside the retention window still cannot exceed
      # this length.
      getter maxlen : Int64

      # Time-based eviction window for managed resource streams, in seconds.
      # `Cron::EventTrim` runs `XTRIM <key> MINID <now - retention>` (the
      # exact form, no `~`), so a stream holds `rate * retention` entries in
      # steady state instead of sitting at its `maxlen` cap. Defaults to 600
      # (10 minutes). `0` disables the resource-stream trim; generic streams
      # use their explicit `generic_streams` configuration instead.
      getter retention_seconds : Int64

      # Cron expression that schedules `Cron::EventLagCheck` (the
      # consumer-lag probe — see `doc/backend/event.md` → Consumer-lag
      # check). Defaults to every 10 minutes.
      getter lag_check_cron : String

      # Cron expression that schedules `Cron::EventTrim` (the time-based
      # stream trim — see `doc/backend/event.md` → Event trim). Defaults to
      # every minute, short against the retention window so the trim
      # overshoot stays bounded.
      getter trim_cron : String

      # Cron expression that schedules `Cron::EventGroupReconcile` (the
      # stale consumer-group reclaim — see `doc/backend/event.md` →
      # Consumer-group reconcile). Defaults to hourly.
      getter group_reconcile_cron : String

      # Idle threshold (seconds) for the consumer-group reclaim. A group the
      # registry names as stale is destroyed only when every consumer has
      # been idle at least this long — a live subscriber reads in a constant
      # loop, so its consumer's `idle` stays low, while a real orphan's keeps
      # growing. Defaults to 3600 (the hourly cron cadence); anything well
      # above the subscriber's `BLOCK` timeout works.
      getter group_reconcile_idle_s : Int64

      # Warn threshold for one consumer group's `XINFO GROUPS` `lag`: a
      # group over the threshold logs a structured warn — trim loss is
      # approaching (the stream is capped by `maxlen`). Defaults to
      # 100,000 — 10% of the default `maxlen`. The lag check also warns on
      # age (a group more than 80% of `retention_seconds` behind).
      getter lag_warn_entries : Int64

      # Stream subscriber tuning.
      getter stream : StreamConfig

      # Generic stream retention loaded from `event.generic_streams` in every
      # process. Input and output arrays are copies, so runtime code cannot
      # alter the deployment policy. The default list is empty.

      def initialize(
        @url : String = "redis://localhost:6379/0",
        @partitions : Int32 = 16,
        @maxlen : Int64 = 1_000_000,
        @retention_seconds : Int64 = 600_i64,
        @lag_check_cron : String = "*/10 * * * *",
        @trim_cron : String = "* * * * *",
        @group_reconcile_cron : String = "0 * * * *",
        @group_reconcile_idle_s : Int64 = 3600_i64,
        @lag_warn_entries : Int64 = 100_000_i64,
        @stream : StreamConfig = StreamConfig.new,
        @generic_streams : Array(GenericStreamConfig) = [] of GenericStreamConfig,
      )
        @generic_streams = @generic_streams.dup
        validate_generic_streams
      end

      def self.from_yaml(raw : YAML::Any) : self
        new(
          url: raw["url"]?.try(&.as_s) || "redis://localhost:6379/0",
          partitions: raw["partitions"]?.try(&.as_i) || 16,
          maxlen: raw["maxlen"]?.try(&.as_i64) || 1_000_000_i64,
          retention_seconds: raw["retention_seconds"]?.try(&.as_i64) || 600_i64,
          lag_check_cron: raw["lag_check_cron"]?.try(&.as_s) || "*/10 * * * *",
          trim_cron: raw["trim_cron"]?.try(&.as_s) || "* * * * *",
          group_reconcile_cron: raw["group_reconcile_cron"]?.try(&.as_s) || "0 * * * *",
          group_reconcile_idle_s: raw["group_reconcile_idle_s"]?.try(&.as_i64) || 3600_i64,
          lag_warn_entries: raw["lag_warn_entries"]?.try(&.as_i64) || 100_000_i64,
          stream: StreamConfig.from_yaml(raw["stream"]?),
          generic_streams: GenericStreamConfig.list_from_yaml(raw["generic_streams"]?)
        )
      end

      # Returns a snapshot of the deployment-loaded generic stream entries.
      def generic_streams : Array(GenericStreamConfig)
        @generic_streams.dup
      end

      # Returns the configured retention for a generic channel, if present.
      def generic_stream_retention(channel : String) : Int64?
        @generic_streams.find { |stream| stream.channel == channel }.try(&.retention_seconds)
      end

      private def validate_generic_streams : Nil
        seen = {} of String => Bool
        @generic_streams.each do |stream|
          if seen.has_key?(stream.channel)
            raise ArgumentError.new("duplicate event.generic_streams channel '#{stream.channel}'")
          end
          seen[stream.channel] = true
        end
      end

      struct StreamConfig
        # Maximum time (seconds) to block waiting for messages.
        getter max_block_time : Float64

        # Minimum time (seconds) to block waiting for messages.
        getter min_block_time : Float64

        # Factor (< 1) used to reduce/increase block time adaptively.
        getter block_time_delta : Float64

        # Maximum number of messages to read per XREADGROUP call.
        getter max_messages_count : Int32

        def initialize(
          @max_block_time : Float64 = 2.0,
          @min_block_time : Float64 = 0.1,
          @block_time_delta : Float64 = 0.7,
          @max_messages_count : Int32 = 10,
        )
        end

        def self.from_yaml(raw : YAML::Any?) : self
          return new if raw.nil? || raw.raw.nil?

          new(
            max_block_time: raw["max_block_time"]?.try(&.as_f) || 2.0,
            min_block_time: raw["min_block_time"]?.try(&.as_f) || 0.1,
            block_time_delta: raw["block_time_delta"]?.try(&.as_f) || 0.7,
            max_messages_count: raw["max_messages_count"]?.try(&.as_i) || 10
          )
        end
      end
    end
  end
end
