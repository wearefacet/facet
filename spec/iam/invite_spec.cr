# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# ── Helpers for Invite specs ────────────────────────────────────────

# Creates a human account WITHOUT a password slot — the state an account is
# in before its first invite. `create_test_account` always seeds a password,
# so the slot is cleared afterwards.
def create_passwordless_account(db, email, status = "pending") : String
  account_id = create_test_account(db, email: email, status: status)
  Facet::Secrets.clear(db, "iam.Account.#{account_id}", "password")
  account_id
end

# Redirects STDOUT to a temp file for the duration of the block and returns
# what was written. The DevAdapter prints emails to stdout, so this captures
# the delivered email body.

# Extracts the raw invite token from a captured email link.
def extract_link_token(email_body : String) : String
  match = email_body.match(%r{/ResetPassword\?token=([0-9a-f]+)})
  raise "no invite link with token found in email" unless match
  match[1]
end

def account_field(db, account_id, field : String) : String?
  db.query_one?("SELECT content->>'#{field}' FROM projections WHERE id = $1", account_id, as: String)
end

describe Facet::IAM::Invite, tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    Facet::BaseEmail.reset_configuration!
    begin
      example.run
    ensure
      redis_cleanup
    end
  end

  # ── Temporary password ──────────────────────────────────────────────

  describe ".generate_temporary_password" do
    it "generates a temporary password and stores its hash and audit event" do
      with_db do |db|
        account_id = create_test_account(db, email: "temp@example.com")

        result = Facet::IAM::Invite.generate_temporary_password(db, account_id)
        password = result.as(Facet::IAM::Invite::Generated).password

        # returns a 16-character dashed password over the 30-symbol alphabet
        password.should match(/^[2-9A-HJKMNP-TV-Z]{4}(-[2-9A-HJKMNP-TV-Z]{4}){3}$/)

        # stores a hash that verifies against the returned plaintext
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "password", password).should be_true

        # forces a password change on next login
        account_field(db, account_id, "must_change_pw").should eq("true")

        # never writes the plaintext password into a LoginEvent
        events = db.query_all(
          "SELECT content::text FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' AND deleted_at IS NULL",
          as: String
        )
        events.each do |content|
          content.should_not contain(password)
        end
      end
    end

    it "refuses a target account above the caller's role ceiling" do
      with_db do |db|
        create_test_role(db, "invite_operator", [
          oauth_perm("read", "*.*"),
          oauth_perm("provision_credentials", "iam.Account"),
        ], 30)
        operator_id = create_test_account(db, email: "invite-operator@example.com",
          roles: ["iam.Roles.invite_operator"], default_role: "iam.Roles.invite_operator")
        target_id = create_test_account(db, email: "invite-ceiling-target@example.com",
          roles: ["iam.Roles.admin"], default_role: "iam.Roles.admin")

        role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.invite_operator").not_nil!
        active_role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
        auth = Facet::RBAC::AuthContext.authenticated(operator_id, active_role)

        # The ceiling is enforced inside the credential transaction, so the
        # service refuses a target promoted above the caller level.
        result = Facet::IAM::Invite.generate_temporary_password(db, target_id,
          set_by: operator_id, auth_context: auth)
        error = result.should be_a(Facet::ServiceError)
        error.status.should eq(403)

        # The original credential is untouched.
        Facet::Secrets.verify(db, "iam.Account.#{target_id}", "password", "test-password").should be_true
      end
    end

    it "clears a pending reset token and regenerates a different password on the upsert path" do
      with_db do |db|
        # clears any pending reset token
        account_id = create_test_account(db, email: "temp@example.com")
        Facet::IAM::Invite.send_invite(db, account_id)
        reset_slot_exists?(db, account_id).should be_true

        Facet::IAM::Invite.generate_temporary_password(db, account_id)

        reset_slot_exists?(db, account_id).should be_false

        # regenerates a different password on a second call (upsert path)
        account_id = create_test_account(db, email: "regenerate@example.com")
        first = Facet::IAM::Invite.generate_temporary_password(db, account_id).as(Facet::IAM::Invite::Generated).password
        second = Facet::IAM::Invite.generate_temporary_password(db, account_id).as(Facet::IAM::Invite::Generated).password

        first.should_not eq(second)
        # The stored hash matches the newest password only.
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "password", second).should be_true
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "password", first).should be_false
      end
    end

    it "rejects service accounts and disabled/suspended accounts" do
      with_db do |db|
        service_id = create_service_account(db, "svc@example.com")
        disabled_id = create_test_account(db, email: "disabled@example.com", status: "disabled")
        suspended_id = create_test_account(db, email: "suspended@example.com", status: "suspended")

        [service_id, disabled_id, suspended_id].each do |account_id|
          result = Facet::IAM::Invite.generate_temporary_password(db, account_id)
          expect_service_error(result, 422)
        end
      end
    end
  end

  # ── Invite link ─────────────────────────────────────────────────────

  describe ".send_invite" do
    it "reports first_invite for passwordless and password-backed accounts" do
      with_db do |db|
        # reports first_invite true when no password slot existed
        passwordless_id = create_passwordless_account(db, "first-invite@example.com")
        result = Facet::IAM::Invite.send_invite(db, passwordless_id)
        result.as(Facet::IAM::Invite::InviteSent).first_invite.should be_true

        # reports first_invite false when a password slot exists
        account_id = create_test_account(db, email: "existing-invite@example.com")
        result = Facet::IAM::Invite.send_invite(db, account_id)
        result.as(Facet::IAM::Invite::InviteSent).first_invite.should be_false
      end
    end

    it "stores the invite token digest and writes the email and audit event" do
      with_db do |db|
        account_id = create_test_account(db, email: "invite@example.com")

        body = capture_stdout { Facet::IAM::Invite.send_invite(db, account_id) }
        token = extract_link_token(body)

        # stores only the digest on the reset slot and emails the raw token
        # The link is a fully-qualified URL over the configured base.
        body.should contain("/ResetPassword?token=#{token}")

        # The value column holds the SHA-256 digest — never the raw token.
        row = db.query_one(
          "SELECT mode, value FROM secrets WHERE domain = 'iam' AND doc_type = 'Account' AND doc_id = $1 AND slot = 'reset'",
          account_id, as: {String, String}
        )
        row[0].should eq("token")
        row[1].should_not eq(token)
        # The digest matches the emailed raw token.
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", token).should be_true

        # states the effective TTL in the email copy, not a hardcoded duration (B-90)
        # config.test.yml sets `iam.change_password_expiration: 3600` — the
        # email must render the TTL derived from that setting.
        expected = Facet::IAM::Helpers.link_validity_text(
          Facet::IAM::Config.change_password_expiration)
        body.should contain("expires in #{expected}.")

        # writes an invite_sent LoginEvent
        login_events(db).should contain("invite_sent")
      end
    end

    it "replaces the pending link on a second invite (old link dead)" do
      with_db do |db|
        account_id = create_test_account(db, email: "invite@example.com")

        body1 = capture_stdout { Facet::IAM::Invite.send_invite(db, account_id) }
        token1 = extract_link_token(body1)

        body2 = capture_stdout { Facet::IAM::Invite.send_invite(db, account_id) }
        token2 = extract_link_token(body2)

        token1.should_not eq(token2)
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", token1).should be_false
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", token2).should be_true
      end
    end

    it "rejects disabled and service accounts and accepts suspended accounts" do
      with_db do |db|
        # rejects disabled accounts without writing a link or event
        account_id = create_test_account(db, email: "disabled-invite@example.com", status: "disabled")

        result = Facet::IAM::Invite.send_invite(db, account_id)
        err = expect_service_error(result, 422)
        err.message.should eq("Account is disabled")

        reset_slot_exists?(db, account_id).should be_false
        login_events(db).should_not contain("invite_sent")

        # rejects service accounts and accepts suspended accounts
        service_id = create_service_account(db, "svc@example.com")
        result = Facet::IAM::Invite.send_invite(db, service_id)
        expect_service_error(result, 422)

        suspended_id = create_test_account(db, email: "suspended@example.com", status: "suspended")
        result2 = Facet::IAM::Invite.send_invite(db, suspended_id)
        result2.should be_a(Facet::IAM::Invite::InviteSent)
      end
    end

    it "refuses a target account above the caller's role ceiling" do
      with_db do |db|
        create_test_role(db, "invite_send_operator", [
          oauth_perm("read", "*.*"),
          oauth_perm("provision_credentials", "iam.Account"),
        ], 30)
        operator_id = create_test_account(db, email: "invite-send-operator@example.com",
          roles: ["iam.Roles.invite_send_operator"], default_role: "iam.Roles.invite_send_operator")
        target_id = create_test_account(db, email: "invite-send-ceiling-target@example.com",
          roles: ["iam.Roles.admin"], default_role: "iam.Roles.admin")

        role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.invite_send_operator").not_nil!
        active_role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
        auth = Facet::RBAC::AuthContext.authenticated(operator_id, active_role)

        # The ceiling is enforced inside the token transaction, so the service
        # refuses a target promoted above the caller level.
        result = Facet::IAM::Invite.send_invite(db, target_id,
          set_by: operator_id, auth_context: auth)
        error = result.should be_a(Facet::ServiceError)
        error.status.should eq(403)

        # No reset token was written and no invite event was recorded.
        reset_slot_exists?(db, target_id).should be_false
        login_events(db).should_not contain("invite_sent")
      end
    end
  end

  # ── Cooldown ────────────────────────────────────────────────────────

  # The suite disables the cooldown by default (config.test.yml); this
  # block installs a config with the cooldown on and restores it after,
  # so the other `.send_invite` examples keep sending twice in a row.
  describe "cooldown" do
    around_each do |example|
      saved = Facet::Config.instance
      Facet::Config.instance = with_invite_cooldown(saved, 300)
      begin
        example.run
      ensure
        Facet::Config.instance = saved
      end
    end

    it "refuses a second invite inside the cooldown window with 429" do
      with_db do |db|
        account_id = create_test_account(db, email: "cool@example.com")

        first = capture_stdout { Facet::IAM::Invite.send_invite(db, account_id) }
        first_token = extract_link_token(first)

        second = Facet::IAM::Invite.send_invite(db, account_id)
        expect_service_error(second, 429)

        # The first link still works — a refused resend never rotates it.
        Facet::Secrets.verify(db, "iam.Account.#{account_id}", "reset", first_token).should be_true
      end
    end

    it "allows a resend once the cooldown window has passed" do
      with_db do |db|
        account_id = create_test_account(db, email: "cool2@example.com")
        capture_stdout { Facet::IAM::Invite.send_invite(db, account_id) }

        # Age the reset slot beyond the 300s window.
        db.exec(
          "UPDATE secrets SET set_at = now() - interval '10 minutes' WHERE domain = 'iam' AND doc_type = 'Account' AND doc_id = $1 AND slot = 'reset'",
          account_id
        )

        result = capture_stdout { Facet::IAM::Invite.send_invite(db, account_id) }
        extract_link_token(result).should_not be_empty
      end
    end

    it "allows the first invite with no prior reset slot" do
      with_db do |db|
        account_id = create_passwordless_account(db, "first@example.com")

        result = Facet::IAM::Invite.send_invite(db, account_id)
        result.should be_a(Facet::IAM::Invite::InviteSent)
      end
    end
  end

  # ── Credential states ───────────────────────────────────────────────

  describe ".credential_states" do
    it "reports one entry per account with slot and document state" do
      with_db do |db|
        bare_id = create_passwordless_account(db, "bare@example.com")
        full_id = create_test_account(db, email: "full@example.com", mfa_enabled: true)
        Facet::IAM::AccountPatch.call(db, full_id, {"must_change_pw" => JSON::Any.new(true)})
        invited_id = create_passwordless_account(db, "invited@example.com")
        Facet::IAM::Invite.send_invite(db, invited_id)

        states = Facet::IAM::Invite.credential_states(db, [bare_id, full_id, invited_id])

        states.size.should eq(3)

        bare = states.find!(&.id.==(bare_id))
        bare.has_password.should be_false
        bare.must_change_pw.should be_false
        bare.mfa_enabled.should be_false
        bare.invite_pending.should be_false
        bare.federated.should be_false

        full = states.find!(&.id.==(full_id))
        full.has_password.should be_true
        full.must_change_pw.should be_true
        full.mfa_enabled.should be_true
        full.invite_pending.should be_false

        invited = states.find!(&.id.==(invited_id))
        invited.has_password.should be_false
        invited.invite_pending.should be_true
      end
    end

    it "reports resend_available_at and returns an empty array for an empty id list" do
      with_db do |db|
        # reports resend_available_at from the reset slot's set_at plus the cooldown
        account_id = create_passwordless_account(db, "resend@example.com")
        Facet::IAM::Invite.send_invite(db, account_id)

        # config.test.yml sets invite_cooldown_seconds: 0, so the window
        # is `set_at + 0` — present but already in the past.
        states = Facet::IAM::Invite.credential_states(db, [account_id])
        states.first.resend_available_at.should_not be_nil

        # No reset slot → nil (never invited).
        bare_id = create_passwordless_account(db, "bare2@example.com")
        Facet::IAM::Invite.credential_states(db, [bare_id]).first.resend_available_at.should be_nil

        # returns an empty array for an empty id list
        Facet::IAM::Invite.credential_states(db, [] of String).should be_empty
      end
    end

    it "ignores an expired reset token for invite_pending" do
      with_db do |db|
        account_id = create_passwordless_account(db, "expired@example.com")
        Facet::IAM::Invite.send_invite(db, account_id)
        db.exec(
          "UPDATE secrets SET expires_at = now() - interval '1 minute' WHERE domain = 'iam' AND doc_type = 'Account' AND doc_id = $1 AND slot = 'reset'",
          account_id
        )

        states = Facet::IAM::Invite.credential_states(db, [account_id])
        states.first.invite_pending.should be_false
      end
    end
  end
end
