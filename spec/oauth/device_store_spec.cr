# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/oauth/device_store"

# OAuth device authorization store (RFC 8628).
#
# Verifies the store-level security properties:
# - **Single-use approval**: a second redeem returns `nil`, and the redeem
#   removes both the device hash and the user-code index.
# - **One decision**: approve and deny fire only while the record is
#   pending; a second decision of either kind fails.
# - **TTL-bounded**: both keys carry the 600-second TTL at issue.
# - **Context-bound**: every stored field round-trips through find.
#
# The store is Redis-backed. Specs use `with_redis`; the `oauth_device:` /
# `oauth_user_code:` prefixes are not covered by `redis_cleanup`, so this
# file cleans its own keyspace.

# Clears the device-store Redis keys (store specs and flow specs share it;
# a redefinition in a later-required file shadows this one, same bodies).
def cleanup_device_redis : Nil
  prefixes = ["oauth_device:", "oauth_user_code:", "oauth_lookup_rl:"]
  with_redis do |r|
    prefixes.each do |prefix|
      r.scan_each(match: "#{prefix}*") { |key| r.del(key) }
    end
  end
end

describe "OAuth::Device — user code helpers" do
  it "generates 8 characters from the no-look-alike alphabet" do
    code = Facet::OAuth::Device.generate_user_code
    code.size.should eq(Facet::OAuth::Device::USER_CODE_LENGTH)
    code.each_char do |c|
      Facet::OAuth::Device::USER_CODE_ALPHABET.includes?(c).should be_true
    end
  end

  it "generates distinct codes across calls" do
    codes = Set(String).new
    20.times { codes << Facet::OAuth::Device.generate_user_code }
    codes.size.should be > 1
  end

  it "formats the display form as XXXX-XXXX" do
    Facet::OAuth::Device.format_user_code("BCDFGHJK").should eq("BCDF-GHJK")
    Facet::OAuth::Device.format_user_code("KMXW").should eq("KMXW")
  end

  it "normalizes case, dashes, and spaces away" do
    Facet::OAuth::Device.normalize_user_code("bcdf-ghjk").should eq("BCDFGHJK")
    Facet::OAuth::Device.normalize_user_code("BCDF ghjk").should eq("BCDFGHJK")
    Facet::OAuth::Device.normalize_user_code("BCDF-GHJK").should eq("BCDFGHJK")
    Facet::OAuth::Device.normalize_user_code(nil).should eq("")
  end

  it "admits only the allowed slug" do
    Facet::OAuth::Device.allowed_slug?("facet-cli").should be_true
    Facet::OAuth::Device.allowed_slug?("test-app").should be_false
  end
end

describe "OAuth::DeviceStore" do
  before_each { cleanup_device_redis }
  after_each { cleanup_device_redis }

  it "issues a device code with the RFC 8628 response fields" do
    issued = Facet::OAuth::DeviceStore.issue(
      client_id: "client_ABC", app_id: "app_01",
      requester_ip: "10.0.0.9", requester_ua: "facet-cli/1.0",
    )
    issued.device_code.should_not be_empty
    issued.user_code.should eq(Facet::OAuth::Device.format_user_code(
      Facet::OAuth::Device.normalize_user_code(issued.user_code)))
    issued.expires_in.should eq(Facet::OAuth::Device::DEVICE_CODE_TTL_S)
    issued.interval.should eq(Facet::OAuth::Device::POLL_INTERVAL_S)
  end

  it "stores only the SHA-256 of the device code, with the TTL on both keys" do
    issued = Facet::OAuth::DeviceStore.issue(
      client_id: "client_ABC", app_id: "app_01", requester_ip: nil, requester_ua: nil,
    )
    normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)
    sha = Facet::OAuth::DeviceStore.device_code_hash(issued.device_code)

    with_redis do |r|
      device_key = "#{Facet::OAuth::DeviceStore::KEY_PREFIX}#{sha}"
      code_key = "#{Facet::OAuth::DeviceStore::USER_CODE_PREFIX}#{normalized}"

      device_ttl = r.ttl(device_key)
      device_ttl.should be_a(Int64)
      device_ttl.as(Int64).should be > 0
      device_ttl.as(Int64).should be <= Facet::OAuth::Device::DEVICE_CODE_TTL_S

      code_ttl = r.ttl(code_key)
      code_ttl.should be_a(Int64)
      code_ttl.as(Int64).should be > 0
      code_ttl.as(Int64).should be <= Facet::OAuth::Device::DEVICE_CODE_TTL_S

      # The index maps the user code to the device record's key suffix.
      r.get(code_key).should eq(sha)
    end
  end

  it "round-trips the record fields through find_by_device_code" do
    issued = Facet::OAuth::DeviceStore.issue(
      client_id: "client_ABC", app_id: "app_01",
      requester_ip: "10.0.0.9", requester_ua: "facet-cli/1.0",
    )
    record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
    record.should_not be_nil
    r = record.not_nil!
    r.client_id.should eq("client_ABC")
    r.app_id.should eq("app_01")
    r.status.should eq("pending")
    r.user_code.should eq(Facet::OAuth::Device.normalize_user_code(issued.user_code))
    r.created_at.should_not be_empty
    r.interval.should eq(Facet::OAuth::Device::POLL_INTERVAL_S)
    r.requester_ip.should eq("10.0.0.9")
    r.requester_ua.should eq("facet-cli/1.0")
    r.account_id.should be_nil
    r.role_id.should be_nil
    r.last_poll_at.should be_nil
  end

  it "resolves the record through the user-code index" do
    issued = issue_device
    display = issued.user_code # "XXXX-XXXX"

    # The route normalizes before it calls the store; the store keys on
    # the normalized value. The normalized form resolves.
    normalized = Facet::OAuth::Device.normalize_user_code(display)
    record = Facet::OAuth::DeviceStore.find_by_user_code(normalized)
    record.should_not be_nil
    record.not_nil!.client_id.should eq("client_ABC")

    # An index value that was never issued misses.
    Facet::OAuth::DeviceStore.find_by_user_code("ZZZZZZZZ").should be_nil
  end

  it "returns nil for an unknown user code and an unknown device code" do
    Facet::OAuth::DeviceStore.find_by_user_code("ZZZZZZZZ").should be_nil
    Facet::OAuth::DeviceStore.find_by_device_code("no_such_device_code").should be_nil
  end

  it "approves a pending record and binds the account and role" do
    issued = issue_device
    normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)

    approved = Facet::OAuth::DeviceStore.approve(normalized, "account_001", "iam.Roles.reader")
    approved.should be_true

    record = Facet::OAuth::DeviceStore.find_by_user_code(normalized)
    record.should_not be_nil
    r = record.not_nil!
    r.status.should eq("approved")
    r.account_id.should eq("account_001")
    r.role_id.should eq("iam.Roles.reader")
  end

  it "rejects a second approve and an approve after deny (one decision)" do
    issued = issue_device
    normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)

    Facet::OAuth::DeviceStore.approve(normalized, "account_001", "iam.Roles.reader").should be_true
    Facet::OAuth::DeviceStore.approve(normalized, "account_002", "iam.Roles.reader").should be_false
    Facet::OAuth::DeviceStore.deny(normalized).should be_false
  end

  it "denies a pending record; approve after deny fails; second deny fails" do
    issued = issue_device
    normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)

    Facet::OAuth::DeviceStore.deny(normalized).should be_true
    record = Facet::OAuth::DeviceStore.find_by_user_code(normalized)
    record.should_not be_nil
    record.not_nil!.status.should eq("denied")

    Facet::OAuth::DeviceStore.deny(normalized).should be_false
    Facet::OAuth::DeviceStore.approve(normalized, "account_001", "iam.Roles.reader").should be_false
  end

  it "fails approve and deny for an unknown code" do
    Facet::OAuth::DeviceStore.approve("ZZZZZZZZ", "account_001", "iam.Roles.reader").should be_false
    Facet::OAuth::DeviceStore.deny("ZZZZZZZZ").should be_false
  end

  it "redeems an approved record once and deletes both keys" do
    issued = issue_device
    normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)
    sha = Facet::OAuth::DeviceStore.device_code_hash(issued.device_code)
    Facet::OAuth::DeviceStore.approve(normalized, "account_001", "iam.Roles.reader").should be_true

    redeemed = Facet::OAuth::DeviceStore.redeem(issued.device_code)
    redeemed.should_not be_nil
    r = redeemed.not_nil!
    r.status.should eq("approved")
    r.account_id.should eq("account_001")
    r.role_id.should eq("iam.Roles.reader")

    # Single-use: the second redeem answers nil, and both keys are gone.
    Facet::OAuth::DeviceStore.redeem(issued.device_code).should be_nil
    Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code).should be_nil
    Facet::OAuth::DeviceStore.find_by_user_code(normalized).should be_nil
    with_redis do |redis|
      redis.get("#{Facet::OAuth::DeviceStore::USER_CODE_PREFIX}#{normalized}").should be_nil
      redis.ttl("#{Facet::OAuth::DeviceStore::KEY_PREFIX}#{sha}").as(Int64).should eq(-2)
    end
  end

  it "refuses to redeem a pending or denied record" do
    issued = issue_device
    normalized = Facet::OAuth::Device.normalize_user_code(issued.user_code)

    Facet::OAuth::DeviceStore.redeem(issued.device_code).should be_nil
    Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code).should_not be_nil

    Facet::OAuth::DeviceStore.deny(normalized).should be_true
    Facet::OAuth::DeviceStore.redeem(issued.device_code).should be_nil
    Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code).should_not be_nil
  end

  it "stamps last_poll_at on record_poll" do
    issued = issue_device
    Facet::OAuth::DeviceStore.record_poll(issued.device_code)

    record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
    record.should_not be_nil
    record.not_nil!.last_poll_at.should_not be_nil
  end

  it "raises the stored interval by 5 on every slow_down" do
    issued = issue_device
    Facet::OAuth::DeviceStore.slow_down(issued.device_code)
    record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
    record.not_nil!.interval.should eq(Facet::OAuth::Device::POLL_INTERVAL_S + 5)

    Facet::OAuth::DeviceStore.slow_down(issued.device_code)
    record = Facet::OAuth::DeviceStore.find_by_device_code(issued.device_code)
    record.not_nil!.interval.should eq(Facet::OAuth::Device::POLL_INTERVAL_S + 10)
  end

  it "issues distinct device codes and user codes" do
    a = issue_device
    b = issue_device
    a.device_code.should_not eq(b.device_code)
    a.user_code.should_not eq(b.user_code)
  end
end

# Issues one pending device record for the store specs.
private def issue_device : Facet::OAuth::DeviceStore::IssuedDevice
  Facet::OAuth::DeviceStore.issue(
    client_id: "client_ABC", app_id: "app_01",
    requester_ip: "10.0.0.9", requester_ua: "facet-cli/1.0",
  )
end
