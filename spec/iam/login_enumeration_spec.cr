# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# Login credential-status / account-enumeration hardening.
#
# An unknown email burns a dummy bcrypt comparison so it costs the same time
# as a wrong password. The account-status and service-account refusals run
# only after the password verifies, so an unauthenticated probe cannot
# distinguish nonexistent / disabled / suspended / service accounts from a
# wrong password.
describe "IAM::Login account-enumeration hardening", tags: ["db", "redis"] do
  before_each do
    redis_cleanup
  end

  after_each do
    redis_cleanup
  end

  it "answers the same generic 401 for unknown email and wrong passwords on every account shape" do
    with_db do |db|
      create_test_account(db, email: "active@example.com", password: "correct-pw")
      create_test_account(db, email: "disabled@example.com", password: "correct-pw", status: "disabled")
      create_test_account(db, email: "suspended@example.com", password: "correct-pw", status: "suspended")
      svc_id = create_test_account(db, email: "svc@example.com", password: "correct-pw")
      db.exec("UPDATE projections SET content = jsonb_set(content, '{service_account}', 'true'::jsonb) WHERE id = $1", svc_id)

      [
        {"unknown@example.com", "anything"},
        {"active@example.com", "wrong-pw"},
        {"disabled@example.com", "wrong-pw"},
        {"suspended@example.com", "wrong-pw"},
        {"svc@example.com", "wrong-pw"},
      ].each do |email, password|
        result = Facet::IAM::Login.call(db, email: email, password: password, cookie: false)
        error = expect_service_error(result, 401)
        error.message.should eq("Invalid credentials")
      end
    end
  end

  it "still refuses disabled, suspended, and service accounts after a correct password" do
    with_db do |db|
      create_test_account(db, email: "disabled-ok@example.com", password: "correct-pw", status: "disabled")
      create_test_account(db, email: "suspended-ok@example.com", password: "correct-pw", status: "suspended")
      svc_id = create_test_account(db, email: "svc-ok@example.com", password: "correct-pw")
      db.exec("UPDATE projections SET content = jsonb_set(content, '{service_account}', 'true'::jsonb) WHERE id = $1", svc_id)

      expect_service_error(
        Facet::IAM::Login.call(db, email: "disabled-ok@example.com", password: "correct-pw", cookie: false),
        403,
      ).message.should eq("Account is disabled")
      expect_service_error(
        Facet::IAM::Login.call(db, email: "suspended-ok@example.com", password: "correct-pw", cookie: false),
        403,
      ).message.should eq("Account is suspended")
      expect_service_error(
        Facet::IAM::Login.call(db, email: "svc-ok@example.com", password: "correct-pw", cookie: false),
        403,
      ).message.should contain("Service accounts")
    end
  end

  it "answers the same remaining_attempts shape for unknown and known emails" do
    with_db do |db|
      create_test_account(db, email: "known-shape@example.com", password: "correct-pw")

      unknown = Facet::IAM::Login.call(db, email: "unknown-shape@example.com",
        password: "anything", cookie: false, ip: "203.0.113.7")
      known = Facet::IAM::Login.call(db, email: "known-shape@example.com",
        password: "wrong-pw", cookie: false, ip: "203.0.113.8")

      unknown_err = expect_service_error(unknown, 401)
      known_err = expect_service_error(known, 401)
      # The presence of `remaining_attempts` must not reveal account existence.
      unknown_err.meta.not_nil!["remaining_attempts"]?.should eq("9")
      known_err.meta.not_nil!["remaining_attempts"]?.should eq("9")
    end
  end

  it "throttles unknown emails by IP so a random-email flood is bounded" do
    with_db do |db|
      ip = "203.0.113.9"
      # Fill the window directly so the spec does not pay the equalizer delay.
      9.times { Facet::IAM::LoginThrottle.increment_ip_attempts(ip) }

      # The tenth attempt is answered 401 (the window is now full)...
      expect_service_error(
        Facet::IAM::Login.call(db, email: "nobody@example.com",
          password: "anything", cookie: false, ip: ip),
        401,
      )
      # ...and the next answers the same 429 the known-account lockout returns.
      expect_service_error(
        Facet::IAM::Login.call(db, email: "nobody@example.com",
          password: "anything", cookie: false, ip: ip),
        429,
      )
    end
  end
end
