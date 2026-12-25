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
end
