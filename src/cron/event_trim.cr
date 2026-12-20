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
    # `retention_seconds <= 0` disables the trim before any Redis call in
    # both `call` and the public `trim`, so an explicit `0` leaves `maxlen`
    # as the only bound.
    class EventTrim
      Log = ::Log.for("facet.cron.event_trim")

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

      # Runs one trim pass against the configured Redis. Builds a client per
      # pass — the cadence is minutes, so a per-pass connection is cheap and
      # keeps the task off the managers' pooled clients.
      def self.call : Nil
        config = Facet::Config.instance.event
        return if config.retention_seconds <= 0

        time_boundary = min_id_for(Time.utc, config.retention_seconds)
        redis = ::Redis::Client.new(URI.parse(config.url))
        begin
          result = trim(redis, time_boundary: time_boundary, retention_seconds: config.retention_seconds)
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

      # The `MINID` boundary for *now* and *retention_seconds*: an entry ID
      # of the form `<ms>-0`, computed once per pass so every stream is
      # trimmed against the same instant.
      def self.min_id_for(now : Time, retention_seconds : Int64) : String
        "#{now.to_unix_ms - retention_seconds * 1000}-0"
      end

      # One pass: for each stream key, trim to
      # `min(time_boundary, lowest last-delivered-id)`. Returns the number of
      # keys whose trim deleted at least one entry and the held streams.
      # `retention_seconds <= 0` disables the pass before any Redis call and
      # returns an empty result. Public (and client-injectable) so specs drive
      # the pass against a real Redis.
      def self.trim(
        redis : ::Redis::Client,
        time_boundary : String,
        retention_seconds : Int64,
      ) : Result
        held = [] of HeldWarn
        return Result.new(trimmed: 0, held: held) if retention_seconds <= 0

        trimmed = 0
        keys_reply = redis.keys("#{EventLagCheck::STREAM_KEY_PREFIX}*")
        return Result.new(trimmed: 0, held: held) unless keys_reply.is_a?(Array)

        time_boundary_ms = EventLagCheck.id_ms(time_boundary)
        now_ms = Time.utc.to_unix_ms

        keys_reply.each do |key|
          stream = key.to_s
          floor_id, pinned = trim_floor(redis, stream, time_boundary)
          if floor_id.nil?
            # Not a stream (or it vanished between KEYS and the read).
            next
          end

          # Exact trim: `XTRIM <key> MINID <id>` (no `~` token). The
          # client helper always emits a two-token strategy pair, so the
          # exact form goes through the raw command. Its reply is the number
          # of entries deleted, so a no-op trim does not count as trimmed.
          deleted = redis.run({"XTRIM", stream, "MINID", floor_id})
          trimmed += 1 if deleted.is_a?(Int64) && deleted > 0

          next unless pin = pinned
          warn = held_warn(redis, stream, pin, floor_id, now_ms, time_boundary_ms, retention_seconds)
          held << warn if warn
        rescue e : ::Redis::Error
          # A key can vanish between KEYS and XTRIM (the keyspace is
          # flushed) or not be a stream — the pass moves on.
          Log.debug { "Event trim: skipped #{stream}: #{e.message}" }
        end

        Result.new(trimmed: trimmed, held: held)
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

      # The `MINID` floor for one stream and the group that pins it, if
      # any. Returns `{nil, nil}` when the key is not a readable stream.
      #
      # The floor is the time boundary, lowered to the lowest eligible
      # `last-delivered-id`. A `0-0` group is eligible when its lag is positive
      # or unknown. An empty caught-up `0-0` group (`lag == 0`) is not eligible.
      # A stream with no groups trims freely to the time boundary.
      private def self.trim_floor(
        redis : ::Redis::Client,
        stream : String,
        time_boundary : String,
      ) : {String?, Pin?}
        groups_reply = redis.xinfo_groups(stream)
        return {nil, nil} unless groups_reply.is_a?(Array)

        lowest_id : String? = nil
        lowest_group : String? = nil
        lowest_lag : Int64? = nil

        groups_reply.each do |group|
          name, lag, last_delivered = EventLagCheck.parse_group(group)
          next if last_delivered.nil?
          # Only an empty caught-up `0-0` group is excluded. Positive or
          # unknown lag means that unread entries still need the `0-0` pin.
          next if last_delivered == "0-0" && lag == 0
          if lowest_id.nil? || id_less?(last_delivered, lowest_id)
            lowest_id = last_delivered
            lowest_group = name
            lowest_lag = lag
          end
        end

        if lowest_id.nil?
          return {time_boundary, nil}
        end

        # Trim to the group's own position: `XTRIM MINID X` removes entries
        # with id `< X`, so the floor is the group's `last-delivered-id`
        # itself. That keeps the last delivered entry — which costs nothing,
        # the group has already read it — and, crucially, keeps every entry
        # that shares its millisecond but carries a higher sequence number:
        # a burst within one millisecond (imports, batch writes) is still
        # unread by the group, and a floor one millisecond past would delete
        # it. The floor is `min(now - retention, this position)`.
        #
        # A `0-0` floor preserves every stream entry: `XTRIM MINID 0-0`
        # removes only IDs below `0-0`, and Redis Streams has no such entry.
        # The next `XREADGROUP >` can therefore return the oldest unread entry.
        if id_less?(lowest_id, time_boundary)
          floor = lowest_id
          group = lowest_group
          return {floor, nil} if group.nil?
          {floor, Pin.new(group: group, held_id: lowest_id, lag: lowest_lag)}
        else
          {time_boundary, nil}
        end
      rescue e : ::Redis::Error
        Log.debug { "Event trim: no groups for key #{stream}: #{e.message}" }
        {nil, nil}
      end

      # Stream entry id ordering: `<ms>-<seq>` compares on the ms part
      # first, then the sequence. Both parts are integers, so a numeric
      # compare is exact — a string compare would put `9-0` above `10-0`.
      private def self.id_less?(a : String, b : String) : Bool
        a_ms, a_seq = split_id(a)
        b_ms, b_seq = split_id(b)
        return a_ms < b_ms unless a_ms == b_ms
        a_seq < b_seq
      end

      private def self.split_id(id : String) : {Int64, Int64}
        ms, _, seq = id.partition('-')
        {ms.to_i64? || 0_i64, seq.to_i64? || 0_i64}
      end
    end
  end
end
