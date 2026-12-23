# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/cron/iam_redis_index_reconcile"

private def cleanup_mb_cron_redis : Nil
  redis_cleanup
  with_redis do |redis|
    redis.scan_each(match: "enroll_account:*") { |key| redis.del(key) }
  end
end

private def mb_cron_members(key : String) : Array(String)
  members = [] of String
  with_redis do |redis|
    result = redis.smembers(key)
    members = result.map(&.to_s) if result.is_a?(Array)
  end
  members
end

private def mb_cron_reconcile : Int32
  removed = 0
  with_redis do |redis|
    removed = Facet::Cron::IamRedisIndexReconcile.reconcile(redis)
  end
  removed
end

private def mb_cron_persist(redis : ::Redis::Client, key : String) : Nil
  redis.eval("return redis.call('PERSIST', KEYS[1])", keys: [key], args: [] of String)
  nil
end

describe Facet::Cron::IamRedisIndexReconcile, tags: "redis" do
  before_each { cleanup_mb_cron_redis }
  after_each { cleanup_mb_cron_redis }

  it "reconciles stale IDs, live replacement, large SSCAN batches, and uses an hourly schedule" do
    # removes only stale IDs from account, app, and enroll sets
    session_id, _ = Facet::IAM::RedisSession.create_app_session(
      account_id: "account_123", active_role: "iam.Roles.admin",
      app: "app_123", client_id: "client_123")
    enroll_token = Facet::IAM::EnrollToken.create_enroll_token(
      "account_123", "iam.Roles.admin", false)
    account_key = "account_sessions:account_123"
    app_key = "app_sessions:app_123"
    enroll_key = "enroll_account:account_123"
    with_redis do |redis|
      redis.sadd(account_key, "stale-session")
      redis.sadd(app_key, "stale-session")
      redis.sadd(enroll_key, "stale-enroll")
      mb_cron_persist(redis, account_key)
      mb_cron_persist(redis, app_key)
      mb_cron_persist(redis, enroll_key)
    end

    mb_cron_reconcile.should eq(3)

    mb_cron_members(account_key).should eq([session_id])
    mb_cron_members(app_key).should eq([session_id])
    mb_cron_members(enroll_key).should eq([enroll_token])

    # Simulate the old crash window: DEL completed, SREM did not.
    with_redis do |redis|
      redis.del("session:#{session_id}")
      redis.del("enroll:#{enroll_token}")
    end
    mb_cron_reconcile.should eq(3)
    mb_cron_members(account_key).should be_empty
    mb_cron_members(app_key).should be_empty
    mb_cron_members(enroll_key).should be_empty

    # keeps a live replacement when an older primary expires and returns to baseline
    cleanup_mb_cron_redis
    old_id, _ = Facet::IAM::RedisSession.create(
      account_id: "account_123", active_role: "iam.Roles.admin")
    live_id, _ = Facet::IAM::RedisSession.create(
      account_id: "account_123", active_role: "iam.Roles.admin")
    account_key = "account_sessions:account_123"
    with_redis do |redis|
      redis.expire("session:#{old_id}", 1)
      mb_cron_persist(redis, account_key)
    end
    sleep 1.1.seconds

    mb_cron_reconcile.should eq(1)
    mb_cron_members(account_key).should eq([live_id])

    with_redis do |redis|
      redis.del("session:#{live_id}")
      mb_cron_persist(redis, account_key)
    end
    mb_cron_reconcile.should eq(1)
    mb_cron_members(account_key).should be_empty

    # reconciles a large set across SSCAN cursor batches
    cleanup_mb_cron_redis
    batch_size_hint = Facet::Redis::Script::RECONCILE_SET_BATCH_SIZE_HINT
    suffix = unique_suffix
    set_key = "account_sessions:batch-#{suffix}"
    members = Array.new((batch_size_hint * 2) + 17) { |index| "batch-#{suffix}-#{index}" }
    live_members = [] of String
    members.each_with_index do |id, index|
      live_members << id if index % 3 == 0
    end
    stale_count = members.size - live_members.size

    ttl_before = 0_i64
    with_redis do |redis|
      members.each_with_index do |id, index|
        redis.set("session:#{id}", "live") if index % 3 == 0
      end
      redis.sadd(set_key, members)
      redis.expire(set_key, 300)
      ttl_before = redis.ttl(set_key)
    end

    backend = Log::MemoryBackend.new
    log = Log.new("spec.iam_redis_index_reconcile", backend, Log::Severity::Debug)
    tracing_redis = Redis::Client.new(URI.parse(Facet::Config.instance.event.url), log)
    begin
      removed = Facet::Redis::Script.reconcile_set(tracing_redis, set_key, "session:")
      commands = backend.entries.map(&.data.[:command].as_s)

      removed.should eq(stale_count)
      evals = commands.select(&.starts_with?("eval "))
      evals.should_not be_empty
      # COUNT does not determine the call count or returned batch sizes.
      evals.each_with_index do |command, index|
        command.should contain("SSCAN")
        command.should contain("COUNT")
        command.should_not contain("SMEMBERS")
        command.should_not contain("redis.call(\"DEL\")")
        command.should_not contain("batch-#{suffix}-")

        parts = command.split(' ')
        offset = parts.size - 5
        parts[offset].should eq("1")
        parts[offset + 1].should eq(set_key)
        parts[offset + 2].should eq("0") if index == 0
        parts[offset + 2].should_not eq("0") if index > 0
        parts[offset + 3].should eq(batch_size_hint.to_s)
        parts[offset + 4].should eq("session:")
      end
      commands.none?(&.starts_with?("sscan ")).should be_true
      commands.none?(&.starts_with?("smembers ")).should be_true
      commands.none?(&.starts_with?("del ")).should be_true
    ensure
      tracing_redis.close
    end

    mb_cron_members(set_key).sort.should eq(live_members.sort)
    with_redis do |redis|
      redis.ttl(set_key).should be > 0
      redis.ttl(set_key).should be <= ttl_before
    end

    # uses a valid hourly schedule
    next_run = Facet::Cron::Parser.new(Facet::Cron::IamRedisIndexReconcile::CRON).next(
      Time.utc(2026, 12, 20, 10, 30, 0))
    next_run.should eq(Time.utc(2026, 12, 20, 11, 0, 0))
  end
end
