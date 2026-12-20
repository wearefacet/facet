# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "redis"
require "../config"
require "./event_lag_check"

module Facet
  module Cron
    # Time-based eviction for the Redis event streams, bounded by the
    # slowest live consumer group.
    #
    # Stream entry IDs are millisecond timestamps, so
    # `XTRIM <key> MINID <now - retention>` is "evict older than T". This
    # task runs on a short cadence (`event.trim_cron`, default every
    # minute) so a stream holds `rate * retention` entries in steady state.
    # `maxlen` stays as the burst cap.
    #
    # The trim never deletes an entry a consumer group has not read yet.
    # `XREADGROUP` runs with `no_ack: true` (there is no Pending Entries
    # List — see `doc/backend/event.md` → Delivery contract), so the only
    # position that holds data back is each group's `last-delivered-id`:
    # entries above it are still unread by that group. The trim floor is
    # therefore
    #
    #     min(now - retention, lowest last-delivered-id across all groups)
    #
    # A group that has fallen past the window pins the stream at its
    # position: the trim holds there, and the pass logs a structured warn so
    # the operator sees the stream outgrow its time bound. A `0-0` group pins
    # when its lag is positive or unknown. `XTRIM MINID 0-0` removes no entry,
    # so every unread entry stays available to `XREADGROUP >`. Its warn uses
    # the oldest stream entry's age and fires only after the retention window.
    # An empty caught-up `0-0` group (`lag == 0`) does not pin. Other caught-up
    # groups keep their quiet-stream trim behavior and never warn. A stream
    # with no groups trims freely to the window.
    #
    # `MINID` is the exact form (no `~`): it deletes every entry older than
    # the boundary. The approximate form trims in whole macro-nodes and
    # leaves a small stream (a single node) untouched — so a quiet stream
    # would never be trimmed, and the time bound would not hold.
    #
    # `TRIM_SCRIPT` reads the groups, selects the floor, and runs `XTRIM` in
    # one atomic Lua call. A new group cannot slip between the read and trim.
    #
    # `retention_seconds <= 0` disables unconfigured resource-stream trims.
    # With no generic configuration, both `call` and the public `trim` return
    # before any Redis call. A positive generic entry still runs with its own
    # window; `maxlen` remains the burst cap in every case.
    class EventTrim
      Log = ::Log.for("facet.cron.event_trim")

      # Reads consumer groups, selects the trim floor, and trims in one atomic
      # Redis call. The return fields are floor, deleted count, pin group, pin
      # id, pin lag, and whether that lag is known. Empty strings represent no
      # pin or an unknown lag without putting nil holes in the reply array.
      TRIM_SCRIPT = <<-LUA
        local function id_parts(id)
          local ms, seq = string.match(id, "^(%d+)%-(%d+)$")
          if ms == nil then
            return 0, 0
          end
          return tonumber(ms), tonumber(seq)
        end

        local function id_less(a, b)
          local a_ms, a_seq = id_parts(a)
          local b_ms, b_seq = id_parts(b)
          if a_ms ~= b_ms then
            return a_ms < b_ms
          end
          return a_seq < b_seq
        end

        local groups = redis.call("XINFO", "GROUPS", KEYS[1])
        local lowest_id = nil
        local lowest_group = nil
        local lowest_lag = nil
        local lowest_lag_known = false

        for _, group in ipairs(groups) do
          local name = ""
          local last_delivered = nil
          local lag = nil
          local lag_known = false

          for i = 1, #group, 2 do
            local field = group[i]
            local value = group[i + 1]
            if field == "name" then
              name = value
            elseif field == "last-delivered-id" then
              last_delivered = value
            elseif field == "lag" and value ~= false and value ~= nil then
              lag = tonumber(value)
              lag_known = lag ~= nil
            end
          end

          if last_delivered ~= nil and last_delivered ~= false then
            local empty_caught_up = last_delivered == "0-0" and lag_known and lag == 0
            if not empty_caught_up then
              if lowest_id == nil or id_less(last_delivered, lowest_id) then
                lowest_id = last_delivered
                lowest_group = name
                lowest_lag = lag
                lowest_lag_known = lag_known
              end
            end
          end
        end

        local floor = ARGV[1]
        local pin_group = ""
        local pin_id = ""
        local pin_lag = ""
        local pin_lag_known = 0

        if lowest_id ~= nil and id_less(lowest_id, ARGV[1]) then
          floor = lowest_id
          if lowest_group ~= nil and lowest_group ~= false and lowest_group ~= "" then
            pin_group = lowest_group
            pin_id = lowest_id
            if lowest_lag_known then
              pin_lag = string.format("%.0f", lowest_lag)
              pin_lag_known = 1
            end
          end
        end

        local deleted = redis.call("XTRIM", KEYS[1], "MINID", floor)
        return {floor, deleted, pin_group, pin_id, pin_lag, pin_lag_known}
      LUA

      # One stream pinned by a slow group — the structured warn payload.
      # `held_id` is the group's `last-delivered-id` (the lowest across the
      # stream's groups). `held_seconds` uses that ID for a nonzero group and
      # the oldest stream entry for a `0-0` group; it never uses `0-0` as an
      # epoch. A nonzero ID with millisecond 0 falls back to the pass's time
      # boundary, and an oldest entry with millisecond 0 skips the warn.
      # `trimmed_to` is the actual `MINID` used. `lag` is nil when Redis
      # could not compute it.
      record HeldWarn,
        stream : String,
        group : String?,
        held_id : String,
        held_seconds : Int64,
        retention_seconds : Int64,
        trimmed_to : String,
        lag : Int64?

      # One pinning group, as read from `XINFO GROUPS`: the lowest
      # `last-delivered-id` on the stream, its group name, and its `lag`.
      record Pin,
        group : String,
        held_id : String,
        lag : Int64?

      record TrimResult,
        floor_id : String,
        pin : Pin?,
        deleted : Int64

      # Runs one trim pass against the configured Redis. Builds a client per
      # pass — the cadence is minutes, so a per-pass connection is cheap and
      # keeps the task off the managers' pooled clients.
      def self.call : Nil
        config = Facet::Config.instance.event
        return if config.retention_seconds <= 0 && config.generic_streams.empty?

        now = Time.utc
        time_boundary = min_id_for(now, config.retention_seconds)
        redis = ::Redis::Client.new(URI.parse(config.url))
        begin
          result = trim(
            redis,
            time_boundary: time_boundary,
            retention_seconds: config.retention_seconds,
            generic_streams: config.generic_streams,
            now: now,
          )
          Log.debug { "Event trim pass: #{result.trimmed} key(s) trimmed, #{result.held.size} held by a group" }
          result.held.each do |warn|
            Log.warn do
              "Stream trim held by a slow consumer group: stream=#{warn.stream} " \
              "group=#{warn.group || "?"} held_id=#{warn.held_id} " \
              "held_for=#{warn.held_seconds}s retention=#{warn.retention_seconds}s " \
              "trimmed_to=#{warn.trimmed_to} lag=#{warn.lag || "?"}"
            end
          end
        ensure
          redis.close
        end
      rescue ex : Exception
        # The scheduler logs and reschedules; re-raise so the task's own
        # span attributes reflect the failure if telemetry is wired.
        Log.error { "Event trim failed: #{ex.message}" }
        raise ex
      end

      # The result of one pass: the number of keys whose trim deleted at
      # least one entry, and every stream whose trim was held back by a
      # consumer group.
      record Result, trimmed : Int32, held : Array(HeldWarn)

      # The time bound for one stream. Generic configuration entries carry
      # their own retention period instead of inheriting the resource window.
      record StreamPolicy,
        time_boundary : String,
        retention_seconds : Int64

      # The `MINID` boundary for *now* and *retention_seconds*: an entry ID
      # of the form `<ms>-0`. Callers use one pass instant and apply each
      # stream's own retention period to that instant.
      def self.min_id_for(now : Time, retention_seconds : Int64) : String
        "#{now.to_unix_ms - retention_seconds * 1000}-0"
      end

      # One pass: trims managed resource streams and configured generic streams
      # to `min(stream time boundary, lowest group position)`. Unconfigured keys
      # outside the resource prefix are never visited. Returns the number of
      # keys whose trim deleted at least one entry and the held streams. A
      # non-positive resource window disables only unconfigured resource streams;
      # positive generic entries still run. Specs can inject a client and time.
      def self.trim(
        redis : ::Redis::Client,
        time_boundary : String,
        retention_seconds : Int64,
        generic_streams : Array(Event::GenericStreamConfig) = [] of Event::GenericStreamConfig,
        now : Time = Time.utc,
        before_atomic_trim : Proc(String, Nil)? = nil,
      ) : Result
        held = [] of HeldWarn
        return Result.new(trimmed: 0, held: held) if retention_seconds <= 0 && generic_streams.empty?

        policies = stream_policies(redis, time_boundary, retention_seconds, generic_streams, now)
        return Result.new(trimmed: 0, held: held) if policies.empty?

        script_sha = redis.script_load(TRIM_SCRIPT)
        trimmed = 0
        now_ms = now.to_unix_ms
        policies.each do |stream, policy|
          trim_result = atomic_trim(redis, script_sha, stream, policy.time_boundary, before_atomic_trim)
          trimmed += 1 if trim_result.deleted > 0
          next unless pin = trim_result.pin
          warn = held_warn(
            redis, stream, pin, trim_result.floor_id, now_ms,
            EventLagCheck.id_ms(policy.time_boundary), policy.retention_seconds
          )
          held << warn if warn
        rescue e : ::Redis::Error
          # A key can vanish before XTRIM (the keyspace is flushed) or not
          # be a stream — the pass moves on.
          Log.debug { "Event trim: skipped #{stream}: #{e.message}" }
        end

        Result.new(trimmed: trimmed, held: held)
      end

      # Runs the group read, floor selection, and exact XTRIM in one Lua call.
      # Redis executes the whole script without another client command between
      # those steps, so a group created before the call is included in the floor.
      private def self.atomic_trim(
        redis : ::Redis::Client,
        script_sha : String,
        stream : String,
        time_boundary : String,
        before_atomic_trim : Proc(String, Nil)?,
      ) : TrimResult
        # Concurrency specs use this hook to recreate a stale read before the
        # atomic script starts. Production callers leave the hook nil.
        before_atomic_trim.try(&.call(stream))
        reply = redis.evalsha(script_sha, keys: [stream], args: [time_boundary]).as(Array)
        group = reply[2].as(String)
        pin = nil
        unless group.empty?
          lag_known = reply[5].as(Int64) == 1
          lag = lag_known ? reply[4].as(String).to_i64? : nil
          pin = Pin.new(group: group, held_id: reply[3].as(String), lag: lag)
        end

        TrimResult.new(
          floor_id: reply[0].as(String),
          pin: pin,
          deleted: reply[1].as(Int64),
        )
      end

      # Builds the explicit stream set for one pass. Managed resource keys keep
      # the default window unless configuration names them. Configured generic
      # keys are added by name, never discovered through a key scan.
      private def self.stream_policies(
        redis : ::Redis::Client,
        time_boundary : String,
        retention_seconds : Int64,
        generic_streams : Array(Event::GenericStreamConfig),
        now : Time,
      ) : Hash(String, StreamPolicy)
        registrations = {} of String => Int64
        generic_streams.each do |stream|
          registrations[stream.channel] = stream.retention_seconds
        end

        policies = {} of String => StreamPolicy
        keys_reply = redis.keys("#{EventLagCheck::STREAM_KEY_PREFIX}*")
        if keys_reply.is_a?(Array)
          keys_reply.each do |key|
            stream = key.to_s
            registered_retention = registrations[stream]?
            stream_retention = registered_retention || retention_seconds
            next if stream_retention <= 0

            boundary = registered_retention ? min_id_for(now, stream_retention) : time_boundary
            policies[stream] = StreamPolicy.new(
              time_boundary: boundary,
              retention_seconds: stream_retention,
            )
          end
        end
        registrations.each do |stream, stream_retention|
          policies[stream] = StreamPolicy.new(
            time_boundary: min_id_for(now, stream_retention),
            retention_seconds: stream_retention,
          )
        end
        policies
      end

      # Builds the held warn for one pinning group, or nil when the group
      # must stay silent.
      private def self.held_warn(
        redis : ::Redis::Client,
        stream : String,
        pin : Pin,
        floor_id : String,
        now_ms : Int64,
        time_boundary_ms : Int64?,
        retention_seconds : Int64,
      ) : HeldWarn?
        # A caught-up group holds no unread entry and never warns. Warn only
        # while unread entries wait (`lag > 0`) or the lag is unknown (`nil`).
        return nil if pin.lag == 0

        held_ms = held_ms_for(redis, stream, pin, time_boundary_ms)
        return nil if held_ms.nil?

        held_seconds = EventLagCheck.age_from_ms(now_ms, held_ms)
        return nil if held_seconds.nil?
        # A `0-0` pin stays silent while its oldest unread entry is inside
        # the retention window. The stream remains pinned at `0-0`.
        return nil if pin.held_id == "0-0" && now_ms - held_ms <= retention_seconds * 1000

        HeldWarn.new(
          stream: stream,
          group: pin.group,
          held_id: pin.held_id,
          held_seconds: held_seconds,
          retention_seconds: retention_seconds,
          trimmed_to: floor_id,
          lag: pin.lag,
        )
      end

      # The held position in milliseconds for age reporting. A `0-0` pin uses
      # the oldest stream entry; a nonzero pin uses its own id, with the pass
      # time boundary as fallback when the id has no usable timestamp.
      private def self.held_ms_for(
        redis : ::Redis::Client,
        stream : String,
        pin : Pin,
        time_boundary_ms : Int64?,
      ) : Int64?
        if pin.held_id == "0-0"
          EventLagCheck.oldest_entry_ms(redis, stream)
        else
          EventLagCheck.id_ms(pin.held_id) || time_boundary_ms
        end
      end
    end
  end
end
