# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"

HTTPTest.init

# The password-reset request endpoint is public. A per-IP cooldown and a
# per-account cooldown stop repeated requests from sending email and
# rotating a live reset token. Both cooldowns are atomic Redis claims
# (`SET ... NX EX`). A request inside a cooldown keeps the
# anti-enumeration contract: it answers 200 `{ok: true}` and does nothing.

private def reset_cooldown_request(email : String, ip : String) : HTTP::Client::Response
  body = %({"email": #{email.to_json}})
  headers = HTTP::Headers{"X-Requested-With" => "XMLHttpRequest"}
  request = HTTP::Request.new("POST", "/Api/iam/password-reset/request", headers: headers, body: body)
  request.remote_address = Socket::IPAddress.new(ip, 50000)
  call_api(request)
end

private def capture_reset_cooldown_mail(&) : String
  STDOUT.flush
  saved_fd = LibC.dup(STDOUT.fd)
  path = File.tempname("spec_reset_cooldown", ".txt")
  file = File.open(path, "w")
  LibC.dup2(file.fd, STDOUT.fd)
  begin
    yield
    STDOUT.flush
  ensure
    LibC.dup2(saved_fd, STDOUT.fd)
    LibC.close(saved_fd)
    file.close
  end
  body = File.read(path)
  File.delete(path) rescue nil
  body
end

private def reset_cooldown_token(body : String) : String
  match = body.match(%r{/ResetPassword\?token=([0-9a-f]+)})
  raise "no reset link with token found in email" unless match
  match[1]
end

describe "POST /Api/iam/password-reset/request cooldown", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    Facet::BaseEmail.reset_configuration!
    saved = Facet::Config.instance
    Facet::Config.instance = with_password_reset_cooldown(saved, 300)
    begin
      example.run
    ensure
      Facet::Config.instance = saved
      redis_cleanup
    end
  end

  it "does not rotate the token or send email inside the per-account cooldown" do
    account_id = with_db do |db|
      create_test_account(db, email: "reset-cool-account@example.com", password: "old-password-1")
    end

    first_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-account@example.com", "203.0.113.10")
      assert_http_status(response, 200)
    end
    first_token = reset_cooldown_token(first_body)

    second_body = capture_reset_cooldown_mail do
      # A different IP isolates the per-account cooldown from the per-IP one.
      response = reset_cooldown_request("reset-cool-account@example.com", "203.0.113.11")
      assert_http_status(response, 200)
      JSON.parse(response.body)["ok"].as_bool.should be_true
    end
    second_body.should_not contain("Reset your Facet password")

    with_db do |db|
      Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", first_token).should be_true
      login_events(db).count("password_reset_requested").should eq(1)
    end
  end

  it "blocks a different account from the same IP inside the per-IP cooldown" do
    first_id, second_id = with_db do |db|
      [
        create_test_account(db, email: "reset-cool-ip-first@example.com", password: "old-password-1"),
        create_test_account(db, email: "reset-cool-ip-second@example.com", password: "old-password-1"),
      ]
    end

    first_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-ip-first@example.com", "203.0.113.20")
      assert_http_status(response, 200)
    end
    first_token = reset_cooldown_token(first_body)

    second_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-ip-second@example.com", "203.0.113.20")
      assert_http_status(response, 200)
      JSON.parse(response.body)["ok"].as_bool.should be_true
    end
    second_body.should_not contain("Reset your Facet password")

    with_db do |db|
      Facet::Secrets.verify(db, "iam.Account.#{first_id}", "reset", first_token).should be_true
      reset_slot_exists?(db, second_id).should be_false
      login_events(db).count("password_reset_requested").should eq(1)
    end
  end

  it "allows a new request after the per-account cooldown expires" do
    account_id = with_db do |db|
      create_test_account(db, email: "reset-cool-account-expire@example.com", password: "old-password-1")
    end

    first_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-account-expire@example.com", "203.0.113.30")
      assert_http_status(response, 200)
    end
    first_token = reset_cooldown_token(first_body)

    with_redis do |r|
      key = "#{Facet::IAM::LoginThrottle::PASSWORD_RESET_ACCOUNT_PREFIX}#{account_id}"
      remaining = r.ttl(key)
      remaining.should be_a(Int64)
      remaining.as(Int64).should be > 0
      # Removing the key simulates the TTL expiry at the end of the window.
      r.del(key)
    end

    second_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-account-expire@example.com", "203.0.113.31")
      assert_http_status(response, 200)
    end
    second_token = reset_cooldown_token(second_body)
    second_token.should_not eq(first_token)

    with_db do |db|
      Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", first_token).should be_false
      Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", second_token).should be_true
      login_events(db).count("password_reset_requested").should eq(2)
    end
  end

  it "allows a request from the same IP after the per-IP cooldown expires" do
    first_id, second_id = with_db do |db|
      [
        create_test_account(db, email: "reset-cool-ip-expire-first@example.com", password: "old-password-1"),
        create_test_account(db, email: "reset-cool-ip-expire-second@example.com", password: "old-password-1"),
      ]
    end

    first_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-ip-expire-first@example.com", "203.0.113.40")
      assert_http_status(response, 200)
    end
    first_token = reset_cooldown_token(first_body)

    with_redis do |r|
      key = "#{Facet::IAM::LoginThrottle::PASSWORD_RESET_IP_PREFIX}203.0.113.40"
      remaining = r.ttl(key)
      remaining.should be_a(Int64)
      remaining.as(Int64).should be > 0
      # Removing the key simulates the TTL expiry at the end of the window.
      r.del(key)
    end

    second_body = capture_reset_cooldown_mail do
      response = reset_cooldown_request("reset-cool-ip-expire-second@example.com", "203.0.113.40")
      assert_http_status(response, 200)
    end
    second_token = reset_cooldown_token(second_body)

    with_db do |db|
      Facet::Secrets.verify(db, "iam.Account.#{first_id}", "reset", first_token).should be_true
      Facet::Secrets.verify(db, "iam.Account.#{second_id}", "reset", second_token).should be_true
      reset_slot_exists?(db, second_id).should be_true
    end
  end
end
