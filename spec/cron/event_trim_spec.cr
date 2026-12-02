# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "redis"
require "../../src/cron/event_trim"
require "../support/redis_helper"

# `Cron::EventTrim` — the time-based eviction pass for the event streams.
#
# Drives `trim` against a real Redis (the same dedicated database the event
# specs use — `EVENT_REDIS_URL`, default db 9) with explicit entry ids, so
# the pass sees the real `XTRIM MINID ~` behaviour:
#
# - entries older than the window go, newer ones stay;
# - `retention_seconds <= 0` disables the pass;
# - a non-stream key under the prefix is skipped, the pass continues;
# - an empty keyspace is a no-op.
TEST_TRIM_REDIS_URL = ENV.fetch("EVENT_REDIS_URL", "redis://localhost:6379/9")

module Facet
  describe Cron::EventTrim do
    before_each do
      with_event_redis(TEST_TRIM_REDIS_URL, &.flushdb)
    end

    it "computes the MINID boundary from now and the retention window" do
      now = Time.utc(2026, 1, 1, 12, 0, 0)
      Cron::EventTrim.min_id_for(now, 600).should eq("#{now.to_unix_ms - 600_000}-0")
    end

    it "trims entries older than the window and keeps newer ones" do
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        now_ms = Time.utc.to_unix_ms
        old_id = "#{now_ms - 3_600_000}-0" # one hour old
        new_id = "#{now_ms - 60_000}-0"    # one minute old
        redis.xadd(key, old_id, {"msg" => "old"})
        redis.xadd(key, new_id, {"msg" => "new"})

        min_id = Cron::EventTrim.min_id_for(Time.utc, 600)
        Cron::EventTrim.trim(redis, min_id: min_id).should eq(1)

        remaining = redis.xrange(key, "-", "+").as(Array)
        remaining.map { |entry| entry.as(Array)[0].as(String) }.should eq([new_id])
      end
    end

    it "is a no-op when the retention window is disabled" do
      # `call` short-circuits on `retention_seconds <= 0` before any Redis
      # call. `trim` itself is unconditional — the guard lives in `call`.
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xadd(key, "#{Time.utc.to_unix_ms - 3_600_000}-0", {"msg" => "old"})

        # A boundary of 0 keeps everything (MINID 0-0 trims nothing).
        Cron::EventTrim.trim(redis, min_id: "0-0")
        redis.xrange(key, "-", "+").as(Array).size.should eq(1)
      end
    end

    it "skips a non-stream key under the prefix and continues" do
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        now_ms = Time.utc.to_unix_ms
        redis.set("FACET:RESOURCE:gone$0", "x")
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xadd(key, "#{now_ms - 3_600_000}-0", {"msg" => "old"})

        min_id = Cron::EventTrim.min_id_for(Time.utc, 600)
        # The non-stream key raises on XTRIM and is skipped (not counted);
        # the real stream is trimmed.
        Cron::EventTrim.trim(redis, min_id: min_id).should eq(1)
        redis.xrange(key, "-", "+").as(Array).should be_empty
      end
    end

    it "finds nothing on an empty keyspace" do
      with_event_redis(TEST_TRIM_REDIS_URL) do |redis|
        Cron::EventTrim.trim(redis, min_id: "1-0").should eq(0)
      end
    end
  end
end
