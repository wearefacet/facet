# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/cron/metrics_active_accounts_trim"

private def mb40_active_accounts_cleanup : Nil
  Facet::MetricsCollectors::ActiveAccounts.reset!
  with_redis(&.del(Facet::MetricsCollectors::ActiveAccounts::KEY))
end

describe Facet::Cron::MetricsActiveAccountsTrim, tags: "redis" do
  before_each { mb40_active_accounts_cleanup }
  after_each { mb40_active_accounts_cleanup }

  it "trims Redis members, touches keys with TTL, evicts idle local touches and exposes the five-minute schedule" do
    # trims old Redis members without a scrape
    now = Time.utc.to_unix.to_i64
    key = Facet::MetricsCollectors::ActiveAccounts::KEY
    with_redis do |redis|
      redis.zadd(key, now - 8 * 86_400, "mb40-old")
      redis.zadd(key, now - 60, "mb40-live")
    end

    Facet::Cron::MetricsActiveAccountsTrim.call

    with_redis do |redis|
      redis.zscore(key, "mb40-old").should be_nil
      redis.zscore(key, "mb40-live").should_not be_nil
    end

    # writes the member and its key TTL in one touch
    mb40_active_accounts_cleanup
    account_id = "mb40-ttl-#{unique_suffix}"
    Facet::MetricsCollectors::ActiveAccounts.touch(account_id)

    with_redis do |redis|
      key = Facet::MetricsCollectors::ActiveAccounts::KEY
      redis.zscore(key, account_id).should_not be_nil
      ttl = redis.ttl(key)
      ttl.should be_a(Int64)
      ttl.as(Int64).should be > 0
      ttl.as(Int64).should be <= Facet::MetricsCollectors::ActiveAccounts::KEY_TTL_SECONDS
    end

    # evicts idle process-local touches and keeps recent entries
    mb40_active_accounts_cleanup
    20.times do |i|
      Facet::MetricsCollectors::ActiveAccounts.touch("mb40-local-#{i}")
    end
    accounts = Facet::MetricsCollectors::ActiveAccounts
    accounts.touch_state_size.should eq(20)

    accounts.evict_idle_touches(Time.instant + 30.seconds).should eq(0)
    accounts.touch_state_size.should eq(20)
    accounts.evict_idle_touches(Time.instant + 61.seconds).should eq(20)
    accounts.touch_state_size.should eq(0)

    # uses the five-minute schedule for parent wiring
    Facet::Cron::MetricsActiveAccountsTrim::TASK_ID.should eq("metrics.active_accounts_trim")
    Facet::Cron::MetricsActiveAccountsTrim::SCHEDULE_KEY.should eq("metrics.active_accounts_trim_cron")
    next_run = Facet::Cron::Parser.new(Facet::Cron::MetricsActiveAccountsTrim::CRON).next(Time.utc(2026, 12, 20, 10, 32, 0))
    next_run.should eq(Time.utc(2026, 12, 20, 10, 35, 0))
  end
end
