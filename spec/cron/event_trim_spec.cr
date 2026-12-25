# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "redis"
require "../../src/cron/event_trim"
require "../support/redis_helper"

# `Cron::EventTrim` — the time-based eviction pass for the event streams,
# bounded by the slowest consumer group.
#
# Drives `trim` against a real Redis (the same dedicated database the event
# specs use — `EVENT_REDIS_URL`, default db 9) with explicit entry ids:
#
# - a stream with no groups trims freely to the time window;
# - a stream with a caught-up group trims to the window;
# - a group behind the window pins the trim at its `last-delivered-id`,
#   which is kept along with any same-millisecond burst above it;
# - a caught-up group whose position is past the window trims silently —
#   lag 0 holds nothing unread, so no warn fires;
# - a group whose lag is unknown (an unread entry was deleted) warns;
# - the lowest `last-delivered-id` wins across several groups;
# - a `0-0` group with unread entries pins at `0-0` and keeps every entry;
# - an empty caught-up `0-0` group stays silent;
# - a non-stream key under the prefix is skipped, the pass continues;
# - an empty keyspace is a no-op.
TEST_TRIM_REDIS_URL = ENV.fetch("EVENT_REDIS_URL", "redis://localhost:6379/9")

private def mb41_generic_streams(channel : String, retention_seconds : Int64 = 600_i64)
  [Facet::Event::GenericStreamConfig.new(channel, retention_seconds)]
end

private def mb41_flush_trim_redis : Nil
  with_event_redis(TEST_TRIM_REDIS_URL, &.flushdb)
end

module Facet
  describe Cron::EventTrim, tags: "redis" do
    before_each do
      mb41_flush_trim_redis
    end

    it "computes boundaries, trims streams and holds at the slowest group" do
      # computes the MINID boundary from now and the retention window
      now = Time.utc(2026, 1, 1, 12, 0, 0)
      Cron::EventTrim.min_id_for(now, 600).should eq("#{now.to_unix_ms - 600_000}-0")

      # trims a group-free stream freely to the window
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        new_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, new_id, {"msg" => "new"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(1)
        result.held.should be_empty
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([new_id])
      end

      # trims a caught-up stream to the window and does not hold
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        new_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, new_id, {"msg" => "new"})
        # The group is created at the tail — it has read up to `new_id`.
        redis.xgroup_create(key, "cg:repl:sales", id: "$")

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.should be_empty
        # The group is caught up (its position is newer than the window), so
        # the trim goes to the time boundary: the one-hour entry goes, the
        # one-minute entry stays inside the window.
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([new_id])
      end

      # holds the trim at a group behind the window and reports it
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        ancient_id = "#{now_ms - 7_200_000}-0" # two hours old
        old_id = "#{now_ms - 3_600_000}-0"     # one hour old
        new_id = "#{now_ms - 60_000}-0"        # one minute old
        redis.xadd(key, ancient_id, {"msg" => "ancient"})
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, new_id, {"msg" => "new"})
        # The group read only the first entry; it still needs `old_id` and
        # `new_id`. Its position is 1 hour behind the 10-minute window.
        redis.xgroup_create(key, "cg:repl:sales", id: ancient_id)

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.size.should eq(1)
        warn = result.held.first
        warn.group.should eq("cg:repl:sales")
        warn.held_id.should eq(ancient_id)
        # The group read `ancient_id` and nothing else — two entries wait
        # above it.
        warn.lag.should eq(2)
        # The group's position is two hours old — well past the 10-minute
        # window, so the alert threshold (`held_seconds >= retention`) holds.
        warn.held_seconds.should be >= 600
        warn.held_seconds.should be >= 3600
        # The floor is the group's own position: the last delivered entry is
        # kept, and nothing above it is removed.
        warn.trimmed_to.should eq(ancient_id)

        # Nothing at or past the group's position is removed.
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([ancient_id, old_id, new_id])
      end

      # keeps a same-millisecond burst above the held group's position
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        ancient_id = "#{now_ms - 7_200_000}-0" # two hours old
        held_ms = now_ms - 3_600_000           # one hour old — past the window
        held_id = "#{held_ms}-0"               # the group's last-delivered-id
        burst_ids = ["#{held_ms}-1", "#{held_ms}-2", "#{held_ms}-3"]
        redis.xadd(key, ancient_id, {"msg" => "ancient"})
        redis.xadd(key, held_id, {"msg" => "held"})
        burst_ids.each { |id| redis.xadd(key, id, {"msg" => "burst"}) }
        # The group read up to `held_id`; the three burst entries share its
        # millisecond but carry higher sequence numbers and are still unread.
        redis.xgroup_create(key, "cg:repl:sales", id: held_id)

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.size.should eq(1)
        warn = result.held.first
        warn.group.should eq("cg:repl:sales")
        warn.held_id.should eq(held_id)
        # Redis cannot compute the lag for a group created at a non-first id
        # (its `entries-read` counter is unknown), so it is nil here — the
        # trim still holds and warns, which is the path under test.
        warn.lag.should be_nil
        # The floor is the group's own position, not one millisecond past it:
        # the last delivered entry is kept, and so is the same-millisecond
        # burst above it. A floor one millisecond past would delete all four.
        warn.trimmed_to.should eq(held_id)

        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([held_id] + burst_ids)
      end

      # uses the lowest last-delivered-id across several groups
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        a_id = "#{now_ms - 7_200_000}-0"
        b_id = "#{now_ms - 3_600_000}-0"
        c_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, a_id, {"msg" => "a"})
        redis.xadd(key, b_id, {"msg" => "b"})
        redis.xadd(key, c_id, {"msg" => "c"})
        # Group A is the slowest — it read only `a`.
        redis.xgroup_create(key, "cg:slow", id: a_id)
        # Group B is caught up.
        redis.xgroup_create(key, "cg:fast", id: "$")

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.size.should eq(1)
        result.held.first.group.should eq("cg:slow")
        result.held.first.held_id.should eq(a_id)
      end

      # keeps unread entries for a 0-0 group and reports the oldest entry age
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        redis.xgroup_create(key, "cg:idle", id: "0", mkstream: true)
        redis.xadd(key, old_id, {"msg" => "old"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(0)
        result.held.size.should eq(1)
        warn = result.held.first
        warn.group.should eq("cg:idle")
        warn.held_id.should eq("0-0")
        warn.trimmed_to.should eq("0-0")
        warn.lag.should eq(1)
        warn.held_seconds.should be >= 3600
        # One hour is expected. An epoch-based value would be years, not hours.
        warn.held_seconds.should be < 86_400

        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([old_id])

        read = redis.xreadgroup(
          "cg:idle", "spec-consumer",
          count: 10,
          no_ack: true,
          streams: {key => ">"}
        )
        messages = read.as(Array)[0].as(Array)[1].as(Array)
        messages.map { |entry| entry.as(Array)[0].as(String) }.should eq([old_id])
      end

      # does not warn for a 0-0 group while its oldest entry is inside retention
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        recent_id = "#{now_ms - 60_000}-0"
        redis.xgroup_create(key, "cg:idle", id: "0", mkstream: true)
        redis.xadd(key, recent_id, {"msg" => "recent"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.should be_empty
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([recent_id])
      end

      # leaves an empty caught-up 0-0 group silent
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xgroup_create(key, "cg:empty", id: "$", mkstream: true)

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(0)
        result.held.should be_empty
        redis.xrange(key, "-", "+").as(Array).should be_empty
      end

      # does not warn when the pinning group is caught up (lag 0)
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0" # one hour old
        mid_id = "#{now_ms - 1_200_000}-0" # twenty minutes old — past the window
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, mid_id, {"msg" => "mid"})
        # The group is created at the tail of a stream whose newest entry is
        # itself past the window: caught up (lag 0), yet its position is
        # older than the boundary. That is a quiet stream, not an incident —
        # the trim runs past the group and no warn fires.
        redis.xgroup_create(key, "cg:repl:sales", id: "$")

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.size.should eq(0)
        # Every entry was read, so the trim goes to the group's own position:
        # the older entry goes, the last delivered entry is kept (it costs
        # nothing — the group already read it).
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([mid_id])
      end

      # warns when the lag is unknown (an unread entry was deleted)
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 7_200_000}-0"  # two hours old
        gone_id = "#{now_ms - 3_600_000}-0" # one hour old, never read
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, gone_id, {"msg" => "gone"})
        # The group read only the first entry; the second was deleted above
        # its position, so Redis cannot compute the lag any more.
        redis.xgroup_create(key, "cg:repl:sales", id: old_id)
        redis.xdel(key, gone_id)

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.held.size.should eq(1)
        result.held.first.group.should eq("cg:repl:sales")
        result.held.first.lag.should be_nil
      end

      # skips a non-stream key under the prefix and continues
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        now_ms = Time.utc.to_unix_ms
        redis.set("FACET:RESOURCE:gone$0", "x")
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xadd(key, "#{now_ms - 3_600_000}-0", {"msg" => "old"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(1)
        redis.xrange(key, "-", "+").as(Array).should be_empty
      end

      # finds nothing on an empty keyspace
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        result = Cron::EventTrim.trim(redis, time_boundary: "1-0", retention_seconds: 600)
        result.trimmed.should eq(0)
        result.held.should be_empty
      end

      # does not count a no-op trim on a stream with nothing older than the boundary
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        recent_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, recent_id, {"msg" => "recent"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(0)
        result.held.should be_empty
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([recent_id])
      end

      # counts only streams whose trim deleted at least one entry
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        now_ms = Time.utc.to_unix_ms
        old_key = "FACET:RESOURCE:sales:Invoice$0"
        recent_key = "FACET:RESOURCE:sales:Invoice$1"
        old_id = "#{now_ms - 3_600_000}-0"
        recent_id = "#{now_ms - 60_000}-0"
        redis.xadd(old_key, old_id, {"msg" => "old"})
        redis.xadd(recent_key, recent_id, {"msg" => "recent"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(1)
        redis.xrange(old_key, "-", "+").as(Array).should be_empty
        remaining = redis.xrange(recent_key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([recent_id])
      end

      # trims old entries on a registered generic stream with its own window
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "facet:spec:registered-retention"
        generic_streams = mb41_generic_streams(key)
        now = Time.utc
        now_ms = now.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        new_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, new_id, {"msg" => "new"})

        result = Cron::EventTrim.trim(
          redis,
          time_boundary: Cron::EventTrim.min_id_for(now, 60),
          retention_seconds: 0_i64,
          generic_streams: generic_streams,
          now: now,
        )

        result.trimmed.should eq(1)
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([new_id])
      end

      # uses YAML registrations from an independent restarted config
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "facet:spec:restarted-config"
        unregistered = "facet:spec:restarted-unregistered"
        raw = YAML.parse(<<-YAML
          url: "#{TEST_TRIM_REDIS_URL}"
          generic_streams:
            - channel: "#{key}"
              retention_seconds: 600
          YAML
        )
        producer_config = Event::Config.from_yaml(raw)
        restarted_config = Event::Config.from_yaml(raw)
        manager = Event::Manager.new(config: producer_config, service_id: "mb41-restart")
        now = Time.utc
        old_id = "#{now.to_unix_ms - 3_600_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(unregistered, old_id, {"msg" => "old"})

        manager.publish(key, ::JSON::Any.new({"msg" => ::JSON::Any.new("new")}))
        result = Cron::EventTrim.trim(
          redis,
          time_boundary: Cron::EventTrim.min_id_for(now, 600),
          retention_seconds: 0_i64,
          generic_streams: restarted_config.generic_streams,
          now: now,
        )

        result.trimmed.should eq(1)
        remaining_ids = redis.xrange(key, "-", "+").as(Array).map do |entry|
          entry.as(Array)[0].as(String)
        end
        remaining_ids.size.should eq(1)
        remaining_ids.includes?(old_id).should be_false
        unregistered_ids = redis.xrange(unregistered, "-", "+").as(Array).map do |entry|
          entry.as(Array)[0].as(String)
        end
        unregistered_ids.should eq([old_id])
      end

      # preserves unread entries and the group position on a registered generic stream
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "facet:spec:registered-unread"
        generic_streams = mb41_generic_streams(key)
        now = Time.utc
        now_ms = now.to_unix_ms
        delivered_id = "#{now_ms - 7_200_000}-0"
        unread_old_id = "#{now_ms - 3_600_000}-0"
        unread_new_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, delivered_id, {"msg" => "delivered"})
        redis.xadd(key, unread_old_id, {"msg" => "unread-old"})
        redis.xadd(key, unread_new_id, {"msg" => "unread-new"})
        redis.xgroup_create(key, "cg:generic", id: delivered_id)

        result = Cron::EventTrim.trim(
          redis,
          time_boundary: Cron::EventTrim.min_id_for(now, 600),
          retention_seconds: 600_i64,
          generic_streams: generic_streams,
          now: now,
        )

        result.trimmed.should eq(0)
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq(
          [delivered_id, unread_old_id, unread_new_id]
        )
        group = redis.xinfo_groups(key).as(Array).first
        Cron::EventLagCheck.parse_group(group)[2].should eq(delivered_id)
      end

      # keeps old entries readable when a zero group follows a stale read
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "facet:spec:atomic-trim-race"
        generic_streams = mb41_generic_streams(key)
        now = Time.utc
        now_ms = now.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        new_id = "#{now_ms - 60_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, new_id, {"msg" => "new"})
        stale_reads = 0
        before_atomic_trim = ->(stream : String) do
          stale_reads += 1
          # Recreate the old interleaving: XINFO reads no groups, then another
          # client creates a zero group before the trim can run.
          redis.xinfo_groups(stream).as(Array).should be_empty
          with_event_redis(TEST_TRIM_REDIS_URL) do |other_redis|
            other_redis.xgroup_create(stream, "cg:race", id: "0")
          end
          nil
        end

        result = Cron::EventTrim.trim(
          redis,
          time_boundary: Cron::EventTrim.min_id_for(now, 600),
          retention_seconds: 0_i64,
          generic_streams: generic_streams,
          now: now,
          before_atomic_trim: before_atomic_trim,
        )

        # The atomic script reads the new 0-0 group in the same call as XTRIM.
        # It cannot use the stale group-free read from the hook.
        stale_reads.should eq(1)
        result.trimmed.should eq(0)
        result.held.size.should eq(1)
        result.held.first.trimmed_to.should eq("0-0")
        remaining_ids = redis.xrange(key, "-", "+").as(Array).map do |entry|
          entry.as(Array)[0].as(String)
        end
        remaining_ids.should eq([old_id, new_id])

        read = redis.xreadgroup(
          "cg:race", "spec-consumer",
          count: 10,
          no_ack: true,
          streams: {key => ">"}
        )
        messages = read.as(Array)[0].as(Array)[1].as(Array)
        messages.map { |entry| entry.as(Array)[0].as(String) }.should eq([old_id, new_id])
      end

      # does not trim an unregistered key outside the resource prefix
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "facet:spec:unregistered-retention"
        now = Time.utc
        old_id = "#{now.to_unix_ms - 3_600_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})

        result = Cron::EventTrim.trim(
          redis,
          time_boundary: Cron::EventTrim.min_id_for(now, 600),
          retention_seconds: 600_i64,
          generic_streams: [] of Event::GenericStreamConfig,
          now: now,
        )

        result.trimmed.should eq(0)
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([old_id])
      end

      # does nothing when the retention window is disabled
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        redis.xadd(key, old_id, {"msg" => "old"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        [0_i64, -1_i64].each do |retention|
          result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: retention)
          result.trimmed.should eq(0)
          result.held.should be_empty
          remaining = redis.xrange(key, "-", "+").as(Array)
          remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([old_id])
        end
      end

      # uses the time boundary for a held nonzero id with millisecond 0
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        untimestamped_id = "0-1"
        unread_id = "#{now_ms - 3_600_000}-0"
        redis.xadd(key, untimestamped_id, {"msg" => "untimestamped"})
        redis.xadd(key, unread_id, {"msg" => "unread"})
        redis.xgroup_create(key, "cg:repl:sales", id: untimestamped_id)

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(0)
        result.held.size.should eq(1)
        warn = result.held.first
        warn.held_id.should eq(untimestamped_id)
        # The id has no usable timestamp, so the pass boundary supplies the
        # age (about the retention window), not the Unix epoch.
        warn.held_seconds.should be >= 600
        warn.held_seconds.should be < 86_400
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([untimestamped_id, unread_id])
      end

      # skips the warn for a 0-0 pin whose oldest entry has millisecond 0
      mb41_flush_trim_redis
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xgroup_create(key, "cg:idle", id: "0", mkstream: true)
        redis.xadd(key, "0-1", {"msg" => "untimestamped"})

        boundary = Cron::EventTrim.min_id_for(Time.utc, 600)
        result = Cron::EventTrim.trim(redis, time_boundary: boundary, retention_seconds: 600)

        result.trimmed.should eq(0)
        result.held.should be_empty
        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq(["0-1"])
      end
    end
  end
end
