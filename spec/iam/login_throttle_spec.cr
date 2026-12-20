# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam/login_throttle"

describe Facet::IAM::LoginThrottle do
  # The IAM Redis state shares one Redis instance across the suite. We clean
  # up all IAM keys before each test.
  before_each do
    redis_cleanup
  end

  after_each do
    redis_cleanup
  end

  it "checks lockout state" do
    Facet::IAM::LoginThrottle.locked_out?("account_123").should be_false
    Facet::IAM::LoginThrottle.set_lockout("account_123")
    Facet::IAM::LoginThrottle.locked_out?("account_123").should be_true
  end

  it "increments and resets password attempts" do
    count = Facet::IAM::LoginThrottle.increment_pwd_attempts("account_123")
    count.should eq(1)
    count = Facet::IAM::LoginThrottle.increment_pwd_attempts("account_123")
    count.should eq(2)

    Facet::IAM::LoginThrottle.get_pwd_attempts("account_123").should eq(2)

    Facet::IAM::LoginThrottle.reset_pwd_attempts("account_123")
    Facet::IAM::LoginThrottle.get_pwd_attempts("account_123").should eq(0)
  end

  it "increments and resets IP attempts" do
    count = Facet::IAM::LoginThrottle.increment_ip_attempts("192.168.1.1")
    count.should eq(1)
    Facet::IAM::LoginThrottle.get_ip_attempts("192.168.1.1").should eq(1)

    Facet::IAM::LoginThrottle.reset_pwd_attempts("account_123", "192.168.1.1")
    Facet::IAM::LoginThrottle.get_ip_attempts("192.168.1.1").should eq(0)
  end

  it "reserves recent-confirmation attempts atomically up to the limit" do
    (1..5).each do |attempt|
      Facet::IAM::LoginThrottle.reserve_mfa_confirm_attempt("account_123", 5).should eq(attempt)
    end
    Facet::IAM::LoginThrottle.reserve_mfa_confirm_attempt("account_123", 5).should be_nil
    Facet::IAM::LoginThrottle.get_mfa_confirm_attempts("account_123").should eq(5)

    Facet::IAM::LoginThrottle.reset_mfa_confirm_attempts("account_123")
    Facet::IAM::LoginThrottle.get_mfa_confirm_attempts("account_123").should eq(0)
    Facet::IAM::LoginThrottle.reserve_mfa_confirm_attempt("account_123", 5).should eq(1)
  end

  it "grants at most the limit under concurrent reservations" do
    results = Channel(Int32?).new
    20.times do
      spawn do
        results.send(Facet::IAM::LoginThrottle.reserve_mfa_confirm_attempt("account_concurrent", 5))
      end
    end
    counts = Array(Int32?).new(20) { results.receive }
    counts.compact.size.should eq(5)
    counts.compact.sort!.should eq([1, 2, 3, 4, 5])
    Facet::IAM::LoginThrottle.get_mfa_confirm_attempts("account_concurrent").should eq(5)
  end

  it "claims password-reset cooldowns atomically per account and IP" do
    Facet::IAM::LoginThrottle.claim_password_reset_account("account_123", 60).should be_true
    Facet::IAM::LoginThrottle.claim_password_reset_account("account_123", 60).should be_false

    Facet::IAM::LoginThrottle.claim_password_reset_ip("203.0.113.5", 60).should be_true
    Facet::IAM::LoginThrottle.claim_password_reset_ip("203.0.113.5", 60).should be_false

    # A missing IP fails open; a zero window disables the guard.
    Facet::IAM::LoginThrottle.claim_password_reset_ip(nil, 60).should be_true
    Facet::IAM::LoginThrottle.claim_password_reset_account("account_456", 0).should be_true
    Facet::IAM::LoginThrottle.claim_password_reset_account("account_456", 0).should be_true
  end
end
