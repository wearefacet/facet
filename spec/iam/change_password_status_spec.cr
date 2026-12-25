# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"

HTTPTest.init

# `POST /Api/iam/change-password` on the one-shot `change_token` path.
#
# A change token minted before an account is disabled must not resurrect that
# account. The route answers the same non-disclosing 401 as an invalid token
# and the credential transaction only flips `pending` → `active`.
private def change_password_with_token(token : String, old_password : String, new_password : String = "new-password-123") : HTTP::Client::Response
  body = %({"change_token": #{token.to_json}, "old_password": #{old_password.to_json}, "new_password": #{new_password.to_json}})
  headers = HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"}
  call_api(HTTP::Request.new("POST", "/Api/iam/change-password", headers: headers, body: body))
end

describe "POST /Api/iam/change-password account status guard", tags: ["db", "redis"] do
  before_each do
    redis_cleanup
  end

  after_each do
    redis_cleanup
  end

  it "refuses a change token for an account disabled after issuance and leaves it disabled" do
    with_db do |db|
      account_id = create_test_account(db, email: "disabled-change@example.com", password: "test-password")
      token = Facet::IAM::PwdChangeToken.create_pwd_change_token(account_id, 3600)

      Facet::IAM::AccountPatch.call(db, account_id,
        {"status" => JSON::Any.new("disabled")}).should be_a(Facet::Document::Update::Result)

      resp = change_password_with_token(token, "test-password")
      assert_http_status(resp, 401)
      JSON.parse(resp.body)["error"].as_s.should eq("Change token is invalid or expired")

      account = Facet::IAM::Helpers.find_account_by_id(db, account_id).not_nil!
      account[:status].should eq("disabled")
      Facet::Secrets.verify(db, "iam.Account.#{account_id}", "password", "test-password").should be_true
    end
  end

  it "still activates a pending account through its change token" do
    with_db do |db|
      account_id = create_test_account(db, email: "pending-change@example.com",
        password: "test-password", status: "pending")
      token = Facet::IAM::PwdChangeToken.create_pwd_change_token(account_id, 3600)

      resp = change_password_with_token(token, "test-password")
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["ok"].as_bool.should be_true

      account = Facet::IAM::Helpers.find_account_by_id(db, account_id).not_nil!
      account[:status].should eq("active")
      Facet::Secrets.verify(db, "iam.Account.#{account_id}", "password", "new-password-123").should be_true
    end
  end
end
