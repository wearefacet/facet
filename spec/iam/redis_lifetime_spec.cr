# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam/login_throttle"
require "../../src/oauth/code_store"

private def mb43_connection_counts(redis : ::Redis::Client) : {Int64, Int64}
  info = redis.info
  {info["total_connections_received"].to_i64, info["connected_clients"].to_i64}
end

private def mb43_assert_client_closed(
  redis : ::Redis::Client,
  before : {Int64, Int64},
  expected_creates : Int64 = 1_i64,
) : Nil
  assert_eventually do
    mb43_connection_counts(redis)[1] == before[1]
  end
  after = mb43_connection_counts(redis)
  (after[0] - before[0]).should eq(expected_creates)
  after[1].should eq(before[1])
end

private def mb43_early_return : String
  Facet::Redis.with_client do |redis|
    redis.ping
    return "early"
  end
end

describe "Redis client lifetimes", tags: "redis" do
  before_each { redis_cleanup }
  after_each { redis_cleanup }

  it "closes one explicit-url client after a successful block" do
    with_redis do |monitor|
      before = mb43_connection_counts(monitor)
      value = Facet::Redis.with_client(Facet::Config.instance.event.url) do |redis|
        redis.ping
        42
      end

      value.should eq(42)
      mb43_assert_client_closed(monitor, before)
    end
  end

  it "closes one client when the block raises" do
    with_redis do |monitor|
      before = mb43_connection_counts(monitor)
      expect_raises(ArgumentError, "boom") do
        Facet::Redis.with_client do |redis|
          redis.ping
          raise ArgumentError.new("boom")
        end
      end

      mb43_assert_client_closed(monitor, before)
    end
  end

  it "closes one client on an early return" do
    with_redis do |monitor|
      before = mb43_connection_counts(monitor)

      mb43_early_return.should eq("early")
      mb43_assert_client_closed(monitor, before)
    end
  end

  it "closes CodeStore clients after issue and consume succeed" do
    with_redis do |monitor|
      before = mb43_connection_counts(monitor)
      code = Facet::OAuth::CodeStore.issue(
        account_id: "account_001",
        role_id: "iam.Roles.admin",
        app_id: "app_01",
        client_id: "client_ABC",
        redirect_uri: "https://app.example.com/cb",
        code_challenge: "challenge_456",
      )
      mb43_assert_client_closed(monitor, before)

      before = mb43_connection_counts(monitor)
      Facet::OAuth::CodeStore.consume(code).should_not be_nil
      mb43_assert_client_closed(monitor, before)
    end
  end

  it "closes the CodeStore client when Redis raises" do
    with_redis do |redis|
      redis.set("#{Facet::OAuth::CodeStore::KEY_PREFIX}broken", "not-a-hash")
    end

    with_redis do |monitor|
      before = mb43_connection_counts(monitor)
      expect_raises(Redis::Error) do
        Facet::OAuth::CodeStore.consume("broken")
      end

      mb43_assert_client_closed(monitor, before)
    end
  end

  it "closes LoginThrottle clients on success and Redis exceptions" do
    with_redis do |monitor|
      before = mb43_connection_counts(monitor)
      Facet::IAM::LoginThrottle.increment_pwd_attempts("account_123").should eq(1)
      mb43_assert_client_closed(monitor, before)
    end

    with_redis do |redis|
      redis.del("pwd_attempts:account_123")
      redis.hset("pwd_attempts:account_123", "field", "not-a-counter")
    end

    with_redis do |monitor|
      before = mb43_connection_counts(monitor)
      expect_raises(Redis::Error) do
        Facet::IAM::LoginThrottle.get_pwd_attempts("account_123")
      end

      mb43_assert_client_closed(monitor, before)
    end
  end
end
