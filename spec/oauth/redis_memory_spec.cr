# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/oauth"

private def cleanup_mb_oauth_redis : Nil
  redis_cleanup
  cleanup_device_redis
end

private def mb_issue_device : Facet::OAuth::DeviceStore::IssuedDevice
  Facet::OAuth::DeviceStore.issue(
    client_id: "client_123", app_id: "app_123",
    requester_ip: "192.0.2.10", requester_ua: "facet-cli/spec")
end

private def mb_device_key(device_code : String) : String
  "#{Facet::OAuth::DeviceStore::KEY_PREFIX}#{Facet::OAuth::DeviceStore.device_code_hash(device_code)}"
end

private def mb_redis_ttl(key : String) : Int64
  ttl = -2_i64
  with_redis do |redis|
    result = redis.ttl(key)
    ttl = result if result.is_a?(Int64)
  end
  ttl
end

private def mb_redis_exists?(key : String) : Bool
  exists = false
  with_redis do |redis|
    result = redis.exists(key)
    exists = result.is_a?(Int64) && result > 0
  end
  exists
end

private def mb_persist(redis : ::Redis::Client, key : String) : Nil
  redis.eval("return redis.call('PERSIST', KEYS[1])", keys: [key], args: [] of String)
  nil
end

describe "OAuth Redis memory bounds", tags: "redis" do
  before_each { cleanup_mb_oauth_redis }
  after_each { cleanup_mb_oauth_redis }

  it "writes an authorization code hash and its TTL in one operation" do
    code = Facet::OAuth::CodeStore.issue(
      account_id: "account_123", role_id: "iam.Roles.admin",
      app_id: "app_123", client_id: "client_123",
      redirect_uri: "https://client.example/callback", code_challenge: "challenge")

    ttl = mb_redis_ttl("#{Facet::OAuth::CodeStore::KEY_PREFIX}#{code}")
    ttl.should be > 0
    ttl.should be <= Facet::OAuth::CodeStore::CODE_TTL_S
    Facet::OAuth::CodeStore.consume(code).should_not be_nil
  end

  it "stamps a live device poll and preserves the current TTL" do
    issued = mb_issue_device
    key = mb_device_key(issued.device_code)
    with_redis(&.expire(key, 120))

    Facet::OAuth::DeviceStore.record_poll(issued.device_code).should be_true

    record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
    record.not_nil!.last_poll_at.should_not be_nil
    ttl = mb_redis_ttl(key)
    ttl.should be > 0
    ttl.should be <= 120
  end

  it "raises a live device interval without replacing its TTL" do
    issued = mb_issue_device
    key = mb_device_key(issued.device_code)
    with_redis(&.expire(key, 120))

    Facet::OAuth::DeviceStore.slow_down(issued.device_code).should be_true

    record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
    record.not_nil!.interval.should eq(Facet::OAuth::Device::POLL_INTERVAL_S + 5)
    ttl = mb_redis_ttl(key)
    ttl.should be > 0
    ttl.should be <= 120
  end

  it "does not recreate a device hash after its read when poll writes race expiry" do
    issued = mb_issue_device
    key = mb_device_key(issued.device_code)
    Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code).should_not be_nil
    with_redis(&.del(key))

    Facet::OAuth::DeviceStore.record_poll(issued.device_code).should be_false
    Facet::OAuth::DeviceStore.slow_down(issued.device_code).should be_false
    mb_redis_exists?(key).should be_false
  end

  it "keeps the device-key count at zero when many expired records are polled" do
    issued_records = Array.new(12) { mb_issue_device }
    issued_records.each do |issued|
      Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code).should_not be_nil
    end
    with_redis do |redis|
      issued_records.each { |issued| redis.del(mb_device_key(issued.device_code)) }
    end

    done = Channel(Nil).new(issued_records.size)
    issued_records.each do |issued|
      spawn do
        Facet::OAuth::DeviceStore.record_poll(issued.device_code).should be_false
        Facet::OAuth::DeviceStore.slow_down(issued.device_code).should be_false
        done.send(nil)
      end
    end
    issued_records.size.times { done.receive }

    keys = [] of String
    with_redis do |redis|
      redis.scan_each(match: "#{Facet::OAuth::DeviceStore::KEY_PREFIX}*") { |key| keys << key }
    end
    keys.should be_empty
  end

  it "answers expired_token for an unknown device code without creating a hash", tags: "db" do
    device_code = "unknown-device-code"
    with_db do |db|
      error = expect_raises(Facet::OAuth::Token::Error) do
        Facet::OAuth::Token.device_grant(db, device_code, "client_123")
      end
      error.error_code.should eq("expired_token")
    end
    mb_redis_exists?(mb_device_key(device_code)).should be_false
  end

  it "repairs an OAuth counter TTL on every hit without extending a valid TTL" do
    key = "#{Facet::OAuth::RateLimiter::KEY_PREFIX}client_123::192.0.2.20"
    Facet::OAuth::RateLimiter.check("client_123", "192.0.2.20", cap: 10, window_s: 60).should be_nil
    with_redis { |redis| mb_persist(redis, key) }

    Facet::OAuth::RateLimiter.check("client_123", "192.0.2.20", cap: 10, window_s: 60).should be_nil
    mb_redis_ttl(key).should be > 0

    with_redis(&.expire(key, 120))
    Facet::OAuth::RateLimiter.check("client_123", "192.0.2.20", cap: 10, window_s: 60).should be_nil
    ttl = mb_redis_ttl(key)
    ttl.should be > 0
    ttl.should be <= 120
  end

  it "repairs the device-account counter even on a throttled hit" do
    key = "oauth_device_code_rl:account_123"
    Facet::OAuth::RateLimiter.check_key(key, 1, 60).should be_nil
    with_redis { |redis| mb_persist(redis, key) }

    throttled = Facet::OAuth::RateLimiter.check_key(key, 1, 60)
    throttled.should_not be_nil
    throttled.not_nil!.count.should eq(2)
    mb_redis_ttl(key).should be > 0
  end
end
