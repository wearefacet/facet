# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

private def cleanup_mb_iam_redis : Nil
  redis_cleanup
  with_redis do |redis|
    ["enroll_account:", "challenge_issue_attempts:", "change_password_attempts:"].each do |prefix|
      redis.scan_each(match: "#{prefix}*") { |key| redis.del(key) }
    end
  end
end

private def mb_redis_members(key : String) : Array(String)
  members = [] of String
  with_redis do |redis|
    result = redis.smembers(key)
    if result.is_a?(Array)
      members = result.map(&.to_s)
    end
  end
  members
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

describe "IAM Redis memory bounds", tags: "redis" do
  before_each { cleanup_mb_iam_redis }
  after_each { cleanup_mb_iam_redis }

  it "keeps session index memberships, TTLs, and revocation clean" do
    # writes session and index TTLs together and deletes every membership
    session_id, _ = Facet::IAM::RedisSession.create_app_session(
      account_id: "account_123", active_role: "iam.Roles.admin",
      app: "app_123", client_id: "client_123")
    session_key = "session:#{session_id}"
    account_key = "account_sessions:account_123"
    app_key = "app_sessions:app_123"

    mb_redis_ttl(session_key).should be > 0
    mb_redis_ttl(account_key).should be > 0
    mb_redis_ttl(app_key).should be > 0

    Facet::IAM::RedisSession.delete(session_id)

    mb_redis_exists?(session_key).should be_false
    mb_redis_members(account_key).should_not contain(session_id)
    mb_redis_members(app_key).should_not contain(session_id)

    cleanup_mb_iam_redis

    # restores index memberships and aligns all TTLs during rotation
    session_id, _ = Facet::IAM::RedisSession.create_app_session(
      account_id: "account_123", active_role: "iam.Roles.admin",
      app: "app_123", client_id: "client_123")
    session_key = "session:#{session_id}"
    account_key = "account_sessions:account_123"
    app_key = "app_sessions:app_123"
    with_redis do |redis|
      redis.del(account_key)
      redis.del(app_key)
      redis.expire(session_key, 30)
    end

    Facet::IAM::RedisSession.rotate(session_id).should_not be_nil

    ttls = [mb_redis_ttl(session_key), mb_redis_ttl(account_key), mb_redis_ttl(app_key)]
    ttls.each(&.should(be > 0))
    (ttls.max - ttls.min).should be <= 1
    mb_redis_members(account_key).should contain(session_id)
    mb_redis_members(app_key).should contain(session_id)
    Facet::IAM::RedisSession.list_account_sessions("account_123").should contain(session_id)

    cleanup_mb_iam_redis

    # removes crash-left IDs before account revocation
    live_id, _ = Facet::IAM::RedisSession.create(
      account_id: "account_123", active_role: "iam.Roles.admin")
    account_key = "account_sessions:account_123"
    with_redis do |redis|
      redis.sadd(account_key, "expired-session")
      mb_persist(redis, account_key)
    end

    Facet::IAM::RedisSession.delete_account_sessions("account_123").should eq(1)

    mb_redis_exists?("session:#{live_id}").should be_false
    mb_redis_members(account_key).should be_empty

    cleanup_mb_iam_redis

    # removes crash-left IDs before app revocation and cleans the account index
    live_id, _ = Facet::IAM::RedisSession.create_app_session(
      account_id: "account_123", active_role: "iam.Roles.admin",
      app: "app_123", client_id: "client_123")
    account_key = "account_sessions:account_123"
    app_key = "app_sessions:app_123"
    with_redis do |redis|
      redis.sadd(app_key, "expired-session")
      mb_persist(redis, app_key)
    end

    Facet::IAM::RedisSession.delete_app_sessions("app_123").should eq(1)

    mb_redis_exists?("session:#{live_id}").should be_false
    mb_redis_members(account_key).should_not contain(live_id)
    mb_redis_members(app_key).should be_empty
  end

  it "bounds enroll tokens, throttle counters and password-change tokens" do
    # deletes enroll tokens and their account memberships on every store path
    account_key = "enroll_account:account_123"
    token = Facet::IAM::EnrollToken.create_enroll_token("account_123", "iam.Roles.admin", false)
    mb_redis_ttl("enroll:#{token}").should be > 0
    mb_redis_ttl(account_key).should be > 0

    Facet::IAM::EnrollToken.delete_enroll_token(token)
    mb_redis_members(account_key).should_not contain(token)

    first = Facet::IAM::EnrollToken.create_enroll_token("account_123", "iam.Roles.admin", false)
    second = Facet::IAM::EnrollToken.create_enroll_token("account_123", "iam.Roles.admin", false)
    Facet::IAM::EnrollToken.delete_account_tokens("account_123")

    Facet::IAM::EnrollToken.load_enroll_token(first).should be_nil
    Facet::IAM::EnrollToken.load_enroll_token(second).should be_nil
    mb_redis_members(account_key).should be_empty

    cleanup_mb_iam_redis

    # does not recreate an expired enroll hash during attempt decrement
    token = Facet::IAM::EnrollToken.create_enroll_token("account_123", "iam.Roles.admin", false)
    key = "enroll:#{token}"
    with_redis do |redis|
      redis.hgetall(key)
      redis.del(key)
    end

    Facet::IAM::EnrollToken.decrement_enroll_attempts(token).should eq(0)
    mb_redis_exists?(key).should be_false

    Facet::IAM::EnrollToken.delete_account_tokens("account_123")
    mb_redis_members("enroll_account:account_123").should be_empty

    cleanup_mb_iam_redis

    # repairs a counter TTL on later hits without extending a valid TTL
    key = "pwd_attempts:account_123"
    Facet::IAM::LoginThrottle.increment_pwd_attempts("account_123").should eq(1)
    mb_redis_ttl(key).should be > 0

    with_redis { |redis| mb_persist(redis, key) }
    Facet::IAM::LoginThrottle.increment_pwd_attempts("account_123").should eq(2)
    mb_redis_ttl(key).should be > 0

    with_redis(&.expire(key, 120))
    Facet::IAM::LoginThrottle.increment_pwd_attempts("account_123").should eq(3)
    ttl = mb_redis_ttl(key)
    ttl.should be > 0
    ttl.should be <= 120

    cleanup_mb_iam_redis

    # repairs a persistent counter even when the reservation limit is reached
    key = "mfa_confirm_attempts:account_123"
    5.times do |index|
      Facet::IAM::LoginThrottle.reserve_mfa_confirm_attempt("account_123", 5).should eq(index + 1)
    end
    with_redis { |redis| mb_persist(redis, key) }

    Facet::IAM::LoginThrottle.reserve_mfa_confirm_attempt("account_123", 5).should be_nil
    mb_redis_ttl(key).should be > 0
    Facet::IAM::LoginThrottle.get_mfa_confirm_attempts("account_123").should eq(5)

    cleanup_mb_iam_redis

    # does not recreate an expired password-change token during consumption
    token = Facet::IAM::PwdChangeToken.create_pwd_change_token("account_123", 60)
    key = "pwd_change:#{token}"
    mb_redis_ttl(key).should be > 0
    with_redis do |redis|
      redis.hgetall(key)
      redis.del(key)
    end

    Facet::IAM::PwdChangeToken.consume_pwd_change_token(token).should be_nil
    mb_redis_exists?(key).should be_false
  end
end
