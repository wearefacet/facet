# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "redis"
require "../../src/cron/event_lag_check"
require "../support/redis_helper"

# `Cron::EventLagCheck` — the read-only consumer-lag probe that warns
# before a slow consumer group reaches the stream trim point.
#
# Drives `scan` against a real Redis (the same dedicated database the
# event specs use — `EVENT_REDIS_URL`, default db 9) so the pass sees the
# real `KEYS` / `XINFO GROUPS` reply shapes:
#
# - threshold warn — a group left behind by newer entries;
# - below-threshold silence;
# - a key that vanishes (a non-stream key makes XINFO GROUPS error, the
#   same rescue a trimmed-away key takes);
# - a stream with no consumer groups.
TEST_LAG_REDIS_URL = ENV.fetch("EVENT_REDIS_URL", "redis://localhost:6379/9")

# Creates a sharded stream key with one consumer group left at the
# stream head, then appends `lag` entries — the group's reported lag.
private def seed_lagging_group(redis, key, group, lag)
  redis.xgroup_create(key, group, id: "0", mkstream: true)
  lag.times { redis.xadd(key, "*", {"msg" => "x"}) }
end

module Facet
  describe Cron::EventLagCheck, tags: "redis" do
    before_each do
      with_event_redis(TEST_LAG_REDIS_URL, &.flushdb)
      Cron::EventLagCheck.reset_gauge
    end

    it "warns per group over the threshold and records the pass max lag" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        seed_lagging_group(redis, "FACET:RESOURCE:sales:Invoice$0", "cg:webhooks:core", 3)
        seed_lagging_group(redis, "FACET:RESOURCE:sales:Invoice$1", "cg:repl:sales", 1)
        # An unrelated key outside the scan prefix — never visited.
        redis.set("OTHER:key", "x")

        warns = Cron::EventLagCheck.scan(redis, warn_entries: 2_i64, maxlen: 1_000_000_i64)

        # Only the group over the threshold warns — the second stream's
        # group (lag 1) stays silent, and the non-prefixed key is not
        # scanned.
        warns.size.should eq(1)
        warn = warns.first
        warn.stream.should eq("FACET:RESOURCE:sales:Invoice$0")
        warn.group.should eq("cg:webhooks:core")
        warn.lag.should eq(3)
        warn.warn_entries.should eq(2)
        warn.maxlen.should eq(1_000_000)
        warn.over_age.should be_false

        # The gauge holds the pass's max — the trim-loss precursor exposed
        # on /Healthcheck.
        Cron::EventLagCheck.max_lag.should eq(3)
      end
    end

    it "stays silent below the threshold but still records the gauge" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        seed_lagging_group(redis, "FACET:RESOURCE:sales:Invoice$0", "cg:hooks:sales", 4)

        warns = Cron::EventLagCheck.scan(redis, warn_entries: 100_i64, maxlen: 1_000_000_i64)

        warns.should be_empty
        Cron::EventLagCheck.max_lag.should eq(4)
      end
    end

    it "skips a key that XINFO GROUPS errors on (vanished between KEYS and the read)" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        seed_lagging_group(redis, "FACET:RESOURCE:sales:Invoice$0", "cg:webhooks:core", 5)
        # A non-stream key inside the scan prefix: KEYS lists it, XINFO
        # GROUPS answers WRONGTYPE — the same rescue path a key trimmed
        # away between the two reads takes.
        redis.set("FACET:RESOURCE:gone$0", "x")

        warns = Cron::EventLagCheck.scan(redis, warn_entries: 2_i64, maxlen: 1_000_000_i64)

        warns.size.should eq(1)
        warns.first.stream.should eq("FACET:RESOURCE:sales:Invoice$0")
        # The surviving key's group still feeds the gauge.
        Cron::EventLagCheck.max_lag.should eq(5)
      end
    end

    it "warns on age past 80% of the retention window even under the count threshold" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        # The group is created at the tail and reads one entry; a newer
        # entry leaves it lag=1 (below the count threshold) but the entry
        # it last delivered is 10 minutes old — past 80% of a 600 s window.
        old_id = "#{now_ms - 600_000}-0"
        new_id = "#{now_ms - 1_000}-0"
        redis.xadd(key, old_id, {"msg" => "x"})
        redis.xgroup_create(key, "cg:repl:sales", id: old_id)
        redis.xadd(key, new_id, {"msg" => "y"})

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        warns.size.should eq(1)
        warn = warns.first
        warn.group.should eq("cg:repl:sales")
        warn.over_age.should be_true
        warn.age_seconds.not_nil!.should be >= 600
      end
    end

    it "uses the oldest entry age for a 0-0 group with unread entries" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 600_000}-0"
        redis.xgroup_create(key, "cg:repl:sales", id: "0", mkstream: true)
        redis.xadd(key, old_id, {"msg" => "x"})

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        warns.size.should eq(1)
        warn = warns.first
        warn.group.should eq("cg:repl:sales")
        warn.lag.should eq(1)
        warn.over_age.should be_true
        warn.age_seconds.not_nil!.should be >= 600
        # The oldest entry is ten minutes old, not at the Unix epoch.
        warn.age_seconds.not_nil!.should be < 86_400
      end
    end

    it "stays silent on age for a caught-up group (lag 0) on a quiet stream" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        # A group created at `$` on a non-empty stream delivers the newest
        # entry at once: lag 0, and the last-delivered-id ages while the
        # stream stays quiet. The trim holds the stream at that id, so the
        # computed age grows without bound — but nothing is pending, so the
        # age bound must not fire.
        old_id = "#{now_ms - 600_000}-0"
        redis.xadd(key, old_id, {"msg" => "x"})
        redis.xgroup_create(key, "cg:webhooks:core", id: "$")

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        warns.should be_empty
        Cron::EventLagCheck.max_lag.should eq(0)
      end
    end

    it "stays silent on age for a group that has never delivered (last-delivered-id 0-0)" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        # A group created with `$` on an empty stream has `last-delivered-id`
        # `0-0` and lag 0. It has no oldest entry and must stay silent, not
        # report an epoch-sized age.
        redis.xgroup_create(key, "cg:repl:sales", id: "$", mkstream: true)

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        warns.should be_empty
      end
    end

    it "stays silent on age when the retention window is disabled" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0"
        new_id = "#{now_ms - 1_000}-0"
        redis.xadd(key, old_id, {"msg" => "x"})
        redis.xgroup_create(key, "cg:repl:sales", id: old_id)
        redis.xadd(key, new_id, {"msg" => "y"})

        # retention_seconds 0 disables the age check — count-only behaviour.
        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 0_i64
        )

        warns.should be_empty
      end
    end

    it "handles a stream with no consumer groups" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        # A stream with entries but no groups.
        redis.xadd("FACET:RESOURCE:sales:Invoice$0", "*", {"msg" => "x"})

        warns = Cron::EventLagCheck.scan(redis, warn_entries: 1_i64, maxlen: 1_000_000_i64)

        warns.should be_empty
        Cron::EventLagCheck.max_lag.should eq(0)
      end
    end

    it "scans registered generic streams and ignores unregistered outside keys" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        registered = "facet:spec:registered-lag"
        unregistered = "facet:spec:unregistered-lag"
        generic_streams = [Event::GenericStreamConfig.new(registered, 600_i64)]
        seed_lagging_group(redis, registered, "cg:generic", 3)
        seed_lagging_group(redis, unregistered, "cg:ignored", 8)

        warns = Cron::EventLagCheck.scan(
          redis,
          warn_entries: 2_i64,
          maxlen: 1_000_000_i64,
          retention_seconds: 0_i64,
          generic_streams: generic_streams,
        )

        warns.size.should eq(1)
        warns.first.stream.should eq(registered)
        warns.first.lag.should eq(3)
        warns.first.retention_seconds.should eq(600_i64)
        # The unregistered group's larger lag never reaches the gauge.
        Cron::EventLagCheck.max_lag.should eq(3)
      end
    end

    it "finds nothing on an empty keyspace" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        warns = Cron::EventLagCheck.scan(redis, warn_entries: 1_i64, maxlen: 1_000_000_i64)

        warns.should be_empty
        Cron::EventLagCheck.max_lag.should eq(0)
      end
    end

    it "warns on age for an unknown-lag group that still has unread entries" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        held_id = "#{now_ms - 700_000}-0"
        deleted_id = "#{now_ms - 300_000}-0"
        unread_id = "#{now_ms - 1_000}-0"
        redis.xadd(key, held_id, {"msg" => "held"})
        redis.xadd(key, deleted_id, {"msg" => "deleted"})
        redis.xadd(key, unread_id, {"msg" => "unread"})
        redis.xgroup_create(key, "cg:repl:sales", id: held_id)
        # Deleting an unread entry above the group position makes Redis
        # unable to compute its lag. One unread entry remains.
        redis.xdel(key, deleted_id)
        parsed_lag = Cron::EventLagCheck.parse_group(redis.xinfo_groups(key).as(Array).first)[1]
        parsed_lag.should be_nil

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        warns.size.should eq(1)
        warn = warns.first
        warn.group.should eq("cg:repl:sales")
        # The fallback counts the one remaining unread entry.
        warn.lag.should eq(1)
        warn.over_age.should be_true
        warn.age_seconds.not_nil!.should be >= 700
        # Seven hundred seconds, not an epoch-sized value.
        warn.age_seconds.not_nil!.should be < 86_400
        Cron::EventLagCheck.max_lag.should eq(1)
      end
    end

    it "warns on count for an unknown-lag group with unread entries over the threshold" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        held_id = "#{now_ms - 60_000}-0"
        deleted_id = "#{now_ms - 50_000}-0"
        redis.xadd(key, held_id, {"msg" => "held"})
        redis.xadd(key, deleted_id, {"msg" => "deleted"})
        unread_ms = now_ms - 10_000
        4.times do |seq|
          redis.xadd(key, "#{unread_ms}-#{seq}", {"msg" => "unread"})
        end
        redis.xgroup_create(key, "cg:repl:sales", id: held_id)
        redis.xdel(key, deleted_id)
        parsed_lag = Cron::EventLagCheck.parse_group(redis.xinfo_groups(key).as(Array).first)[1]
        parsed_lag.should be_nil

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 2_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        warns.size.should eq(1)
        warn = warns.first
        warn.group.should eq("cg:repl:sales")
        # Four unread entries exist; the bounded XRANGE reply stops at
        # warn_entries + 1, which still exceeds the threshold.
        warn.lag.should eq(3)
        warn.over_age.should be_false
        Cron::EventLagCheck.max_lag.should eq(3)
      end
    end

    it "stays silent for a caught-up group whose lag is unknown" do
      with_event_redis(TEST_LAG_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        held_id = "#{now_ms - 700_000}-0"
        deleted_id = "#{now_ms - 300_000}-0"
        redis.xadd(key, held_id, {"msg" => "held"})
        redis.xadd(key, deleted_id, {"msg" => "deleted"})
        redis.xgroup_create(key, "cg:repl:sales", id: held_id)
        redis.xdel(key, deleted_id)
        parsed_lag = Cron::EventLagCheck.parse_group(redis.xinfo_groups(key).as(Array).first)[1]
        parsed_lag.should be_nil

        warns = Cron::EventLagCheck.scan(
          redis, warn_entries: 100_i64, maxlen: 1_000_000_i64, retention_seconds: 600_i64
        )

        # No entry waits above last-delivered-id: the old position is safe.
        warns.should be_empty
        Cron::EventLagCheck.max_lag.should eq(0)
      end
    end

    it "treats millisecond 0 as no usable timestamp" do
      Cron::EventLagCheck.id_ms("0-1").should be_nil
      Cron::EventLagCheck.id_ms("1000-1").should eq(1000)
    end
  end
end
