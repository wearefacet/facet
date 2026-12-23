# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/notifications/send"
require "../../src/notifications/instant_email_job"
require "../../src/notifications/digest_email_job"
require "../../src/notifications/email_channel"
require "../../src/cron/notification_email_digest"
require "../../src/jobs/queries"

class FailingNotificationEmailAdapter < Carbon::Adapter
  def deliver_now(email : Carbon::Email) : Nil
    raise "forced digest delivery failure for #{email.subject}"
  end
end

class InspectableDigestEmailJob < Facet::Notification::DigestEmailJob
  def claim_rows(db : DB::Connection, account_id : String, cutoff : Time)
    claim(db, account_id, cutoff)
  end
end

# Swaps the config singleton so `notifications.email.*` carries test values,
# then restores it. The email adapter resolves to the dev adapter (the suite
# default), whose `delivered_emails` captures every send.
def with_notification_config(
  *,
  enabled : Bool = true,
  digest_min_age_s : Int32 = 120,
  digest_max_items : Int32 = 20,
  instant_delay_s : Int32 = 60,
  max_age_hours : Int32 = 24,
  &block
)
  original = Facet::Config.instance
  Facet::Config.instance = Facet::Config.new(
    artifact_grant_secret: "test-secret",
    notifications: Facet::Config::NotificationsConfig.new(
      enabled: enabled,
      digest_min_age_s: digest_min_age_s,
      digest_max_items: digest_max_items,
      instant_delay_s: instant_delay_s,
      max_age_hours: max_age_hours,
    ),
  )
  block.call
ensure
  Facet::Config.instance = original || Facet::Config.instance
end

# Sets the account's `notifications.email` mode.
def set_email_mode(db, account_id, mode : String) : Nil
  Facet::Settings::Service.update(db, account_id, "notifications", "email", JSON::Any.new(mode))
end

# The `email_state` of one notification row.
def email_state_of(db, notification_id : String) : String?
  db.query_one?("SELECT email_state FROM notifications WHERE id = $1", notification_id, as: String?)
end

# The digest claim token of one notification row.
def digest_claim_token_of(db, notification_id : String) : String?
  db.query_one?("SELECT digest_claim_token FROM notifications WHERE id = $1", notification_id, as: String?)
end

# The `notification_email` / `notification_digest` job rows, by kind.
def job_rows(db, kind : String) : Array({id: String, run_after: Time?})
  db.query_all(
    "SELECT id, run_after FROM background_jobs WHERE kind = $1 ORDER BY id",
    kind,
  ) { |rs| {id: rs.read(String), run_after: rs.read(Time?)} }
end

# Runs one instant email job for `notification_id`.
def run_instant(db, notification_id : String) : Facet::Jobs::Handler::Result
  job = Facet::Jobs::Job.new(
    id: "job", kind: Facet::Notification::InstantEmailJob::KIND,
    payload: JSON.parse(%({"notification_id":"#{notification_id}"})),
    attempts: 1, max_attempts: 3, backoff: [60, 300, 1800],
  )
  Facet::Notification::InstantEmailJob.new.execute(job)
end

# Runs one digest email job for `account_id` at `cutoff`.
def run_digest(db, account_id : String, cutoff : Time) : Facet::Jobs::Handler::Result
  job = Facet::Jobs::Job.new(
    id: "job", kind: Facet::Notification::DigestEmailJob::KIND,
    payload: JSON.parse(%({"account_id":"#{account_id}","cutoff":"#{cutoff.to_rfc3339}"})),
    attempts: 1, max_attempts: 3, backoff: [60, 300, 1800],
  )
  Facet::Notification::DigestEmailJob.new.execute(job)
end

describe "notification email channel", tags: "db" do
  around_each do |example|
    Carbon::DevAdapter.reset
    Facet::BaseEmail.reset_configuration!
    with_db(&.exec("TRUNCATE notifications"))
    with_db(&.exec("TRUNCATE background_jobs"))
    example.run
  ensure
    Carbon::DevAdapter.reset
    Facet::BaseEmail.reset_configuration!
    with_db(&.exec("TRUNCATE notifications"))
    with_db(&.exec("TRUNCATE background_jobs"))
  end

  # ── Send.send hook ────────────────────────────────────────────────────

  describe "Send.send" do
    it "enqueues exactly one instant job for an instant-mode recipient" do
      with_notification_config(instant_delay_s: 60) do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")
          before = Time.utc

          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )

          jobs = job_rows(db, Facet::Notification::InstantEmailJob::KIND)
          jobs.size.should eq(1)
          # `run_after` is truncated to whole seconds; allow the slack.
          jobs[0][:run_after].not_nil!.should be >= before + 59.seconds
        end
      end
    end

    it "enqueues nothing for a digest recipient" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")

          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )

          job_rows(db, Facet::Notification::InstantEmailJob::KIND).should be_empty
        end
      end
    end

    it "enqueues nothing for an off recipient" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "off")

          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )

          job_rows(db, Facet::Notification::InstantEmailJob::KIND).should be_empty
        end
      end
    end

    it "enqueues nothing when the instance switch is off" do
      with_notification_config(enabled: false) do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")

          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )

          job_rows(db, Facet::Notification::InstantEmailJob::KIND).should be_empty
        end
      end
    end

    it "leaves neither the row nor the job when the transaction rolls back" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")

          begin
            Facet::Database.with_transaction(db) do |txn|
              Facet::Notification::Send.send(
                txn, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
                "leave_approved", "Approved",
              )
              raise "boom"
            end
          rescue
          end

          db.query_one("SELECT count(*) FROM notifications", as: Int64).should eq(0)
          job_rows(db, Facet::Notification::InstantEmailJob::KIND).should be_empty
        end
      end
    end
  end

  # ── Instant job ───────────────────────────────────────────────────────

  describe "InstantEmailJob" do
    it "sends on an unread pending row and marks it sent" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")
          result = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )

          run_instant(db, result.id).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)

          Carbon::DevAdapter.delivered_emails.size.should eq(1)
          email_state_of(db, result.id).should eq("sent")
        end
      end
    end

    it "no-ops on a read row" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")
          result = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )
          db.exec("UPDATE notifications SET read_at = now() WHERE id = $1", result.id)

          run_instant(db, result.id).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)
          Carbon::DevAdapter.delivered_emails.should be_empty
          email_state_of(db, result.id).should be_nil
        end
      end
    end

    it "no-ops on an already-handled row" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")
          result = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )
          db.exec("UPDATE notifications SET email_state = 'sent' WHERE id = $1", result.id)

          run_instant(db, result.id).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)
          Carbon::DevAdapter.delivered_emails.should be_empty
        end
      end
    end

    it "no-ops on a row older than max_age_hours" do
      with_notification_config(max_age_hours: 1) do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")
          result = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )
          db.exec("UPDATE notifications SET created_at = now() - interval '2 hours' WHERE id = $1", result.id)

          run_instant(db, result.id).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)
          Carbon::DevAdapter.delivered_emails.should be_empty
        end
      end
    end

    it "skips a service account" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          db.exec("UPDATE projections SET content = jsonb_set(content, '{service_account}', 'true') WHERE id = $1", account_id)
          set_email_mode(db, account_id, "instant")
          result = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )

          run_instant(db, result.id).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)
          Carbon::DevAdapter.delivered_emails.should be_empty
          email_state_of(db, result.id).should eq("skipped")
        end
      end
    end

    it "releases the row when the mode is no longer instant" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "instant")
          result = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )
          set_email_mode(db, account_id, "digest")

          run_instant(db, result.id).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)
          Carbon::DevAdapter.delivered_emails.should be_empty
          email_state_of(db, result.id).should be_nil
        end
      end
    end
  end

  # ── Digest job ────────────────────────────────────────────────────────

  describe "DigestEmailJob" do
    it "sends one digest with the account's pending rows" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          3.times do
            Facet::Notification::Send.send(
              db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
              "leave_approved", "Approved",
            )
          end

          run_digest(db, account_id, Time.utc + 1.second).status.should eq(Facet::Jobs::Handler::Kind::Succeeded)

          Carbon::DevAdapter.delivered_emails.size.should eq(1)
          email = Carbon::DevAdapter.delivered_emails.first
          email.subject.should eq("3 new notifications on Facet")
          db.query_one("SELECT count(*) FROM notifications WHERE email_state = 'sent'", as: Int64).should eq(3)
        end
      end
    end

    it "uses the title as the subject for a single row" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Your leave was approved",
          )

          run_digest(db, account_id, Time.utc + 1.second)

          Carbon::DevAdapter.delivered_emails.first.subject.should eq("Your leave was approved")
        end
      end
    end

    it "materializes only digest_max_items full rows with the scalar total" do
      with_notification_config(digest_max_items: 2) do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          3.times do |i|
            Facet::Notification::Send.send(
              db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
              "leave_approved", "Approved #{i}",
            )
          end

          claimed = InspectableDigestEmailJob.new.claim_rows(db, account_id, Time.utc + 1.second)

          claimed.rows.size.should eq(2)
          claimed.rows.map(&.title).should eq(["Approved 2", "Approved 1"])
          claimed.total.should eq(3)
          claimed.token.should_not be_empty
          db.query_one("SELECT count(*) FROM notifications WHERE email_state = 'sent'", as: Int64).should eq(3)
          db.query_one(
            "SELECT count(*) FROM notifications WHERE digest_claim_token = $1",
            claimed.token, as: Int64).should eq(3)
        end
      end
    end

    it "caps full rows at digest_max_items and keeps the scalar overflow total" do
      with_notification_config(digest_max_items: 2) do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          3.times do |i|
            Facet::Notification::Send.send(
              db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
              "leave_approved", "Approved #{i}",
            )
          end

          run_digest(db, account_id, Time.utc + 1.second)

          Carbon::DevAdapter.delivered_emails.size.should eq(1)
          email = Carbon::DevAdapter.delivered_emails.first
          email.subject.should eq("3 new notifications on Facet")
          html = email.html_body.not_nil!
          html.should contain("and 1 more")
          html.should contain("Approved 2")
          html.should contain("Approved 1")
          html.should_not contain("Approved 0")
          db.query_one("SELECT count(*) FROM notifications WHERE email_state = 'sent'", as: Int64).should eq(3)
          db.query_one("SELECT count(*) FROM notifications WHERE digest_claim_token IS NOT NULL", as: Int64).should eq(0)
        end
      end
    end

    it "releases only the failed job's token" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          own = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "Own",
          )
          other = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "Other",
          )
          db.exec(
            "UPDATE notifications SET email_state = 'sent', digest_claim_token = 'other-token' WHERE id = $1",
            other.id,
          )
          Facet::BaseEmail.configure!
          Facet::BaseEmail.settings.adapter = FailingNotificationEmailAdapter.new

          run_digest(db, account_id, Time.utc + 1.second).status.should eq(Facet::Jobs::Handler::Kind::Failed)

          email_state_of(db, own.id).should be_nil
          digest_claim_token_of(db, own.id).should be_nil
          email_state_of(db, other.id).should eq("sent")
          digest_claim_token_of(db, other.id).should eq("other-token")
        end
      end
    end

    it "skips only the ineligible job's token" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          db.exec("UPDATE projections SET content = jsonb_set(content, '{service_account}', 'true') WHERE id = $1", account_id)
          set_email_mode(db, account_id, "digest")
          own = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "Own",
          )
          other = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "Other",
          )
          db.exec(
            "UPDATE notifications SET email_state = 'sent', digest_claim_token = 'other-token' WHERE id = $1",
            other.id,
          )

          run_digest(db, account_id, Time.utc + 1.second)

          email_state_of(db, own.id).should eq("skipped")
          digest_claim_token_of(db, own.id).should be_nil
          email_state_of(db, other.id).should eq("sent")
          digest_claim_token_of(db, other.id).should eq("other-token")
        end
      end
    end

    it "leaves a second account's claim token untouched" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db, email: "a-#{unique_suffix}@example.com")
          other_account_id = create_test_account(db, email: "b-#{unique_suffix}@example.com")
          set_email_mode(db, account_id, "digest")
          own = Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "Own",
          )
          other = Facet::Notification::Send.send(
            db, other_account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "Other",
          )
          db.exec(
            "UPDATE notifications SET email_state = 'sent', digest_claim_token = 'other-account-token' WHERE id = $1",
            other.id,
          )

          run_digest(db, account_id, Time.utc + 1.second)

          email_state_of(db, own.id).should eq("sent")
          digest_claim_token_of(db, own.id).should be_nil
          email_state_of(db, other.id).should eq("sent")
          digest_claim_token_of(db, other.id).should eq("other-account-token")
        end
      end
    end

    it "escapes an HTML payload in the html part" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "<script>alert(1)</script>",
          )

          run_digest(db, account_id, Time.utc + 1.second)

          html = Carbon::DevAdapter.delivered_emails.first.html_body.not_nil!
          html.should contain("&lt;script&gt;")
          html.should_not contain("<script>alert(1)</script>")
        end
      end
    end

    it "is a no-op when a concurrent job already claimed the rows" do
      with_notification_config do
        with_db do |db|
          account_id = create_test_account(db)
          set_email_mode(db, account_id, "digest")
          Facet::Notification::Send.send(
            db, account_id, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid,
            "leave_approved", "Approved",
          )
          cutoff = Time.utc + 1.second

          run_digest(db, account_id, cutoff)
          run_digest(db, account_id, cutoff)

          Carbon::DevAdapter.delivered_emails.size.should eq(1)
        end
      end
    end
  end

  # ── Hourly sweep ──────────────────────────────────────────────────────

  describe "Cron::NotificationEmailDigest" do
    it "enqueues one digest job per account with a backlog" do
      with_notification_config(digest_min_age_s: 0) do
        with_db do |db|
          a = create_test_account(db, email: "a@example.com", doc_id: "01ACC_A")
          b = create_test_account(db, email: "b@example.com", doc_id: "01ACC_B")
          set_email_mode(db, a, "digest")
          set_email_mode(db, b, "digest")
          Facet::Notification::Send.send(db, a, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
          Facet::Notification::Send.send(db, b, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
        end

        Facet::Cron::NotificationEmailDigest.call

        with_db do |db|
          job_rows(db, Facet::Notification::DigestEmailJob::KIND).size.should eq(2)
        end
      end
    end

    it "enqueues keyset batches once in account order with one cutoff" do
      account_count = Facet::Cron::NotificationEmailDigest::BATCH_SIZE + 1
      with_notification_config(digest_min_age_s: 0) do
        with_db do |db|
          db.exec(
            <<-SQL
              INSERT INTO notifications
                (id, account_id, domain, doc_type, doc_id, kind, title, created_at)
              SELECT format('fanout-%s-%s', account_num, copy_num),
                     format('fanout-account-%s', lpad(account_num::text, 4, '0')),
                     'hr', 'LeaveRequest', format('doc-%s-%s', account_num, copy_num),
                     'k', 'T', now() - interval '2 seconds'
                FROM generate_series(1, #{account_count}) AS accounts(account_num)
               CROSS JOIN generate_series(1, 2) AS copies(copy_num)
            SQL
          )
        end

        Facet::Cron::NotificationEmailDigest.call

        with_db do |db|
          jobs = db.query_all(
            "SELECT payload->>'account_id', payload->>'cutoff'
               FROM background_jobs
              WHERE kind = $1
              ORDER BY id",
            Facet::Notification::DigestEmailJob::KIND,
          ) { |rs| {account_id: rs.read(String), cutoff: rs.read(String)} }
          expected = (1..account_count).map { |i| "fanout-account-#{i.to_s.rjust(4, '0')}" }
          jobs.map { |job| job[:account_id] }.should eq(expected)
          jobs.map { |job| job[:cutoff] }.uniq!.size.should eq(1)
        end
      end
    end

    it "respects digest_min_age" do
      with_notification_config(digest_min_age_s: 3600) do
        with_db do |db|
          a = create_test_account(db)
          set_email_mode(db, a, "digest")
          Facet::Notification::Send.send(db, a, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
        end

        Facet::Cron::NotificationEmailDigest.call

        with_db do |db|
          job_rows(db, Facet::Notification::DigestEmailJob::KIND).should be_empty
        end
      end
    end

    it "marks read, old and off rows skipped" do
      with_notification_config(digest_min_age_s: 0, max_age_hours: 1) do
        with_db do |db|
          off = create_test_account(db, email: "off@example.com", doc_id: "01ACC_OFF")
          set_email_mode(db, off, "off")
          Facet::Notification::Send.send(db, off, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")

          old = create_test_account(db, email: "old@example.com", doc_id: "01ACC_OLD")
          set_email_mode(db, old, "digest")
          Facet::Notification::Send.send(db, old, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
          db.exec("UPDATE notifications SET created_at = now() - interval '2 hours' WHERE account_id = $1", old)

          read = create_test_account(db, email: "read@example.com", doc_id: "01ACC_READ")
          set_email_mode(db, read, "digest")
          read_row = Facet::Notification::Send.send(db, read, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
          db.exec("UPDATE notifications SET read_at = now() WHERE id = $1", read_row.id)
        end

        Facet::Cron::NotificationEmailDigest.call

        with_db do |db|
          db.query_one("SELECT count(*) FROM notifications WHERE email_state IS NULL", as: Int64).should eq(0)
          job_rows(db, Facet::Notification::DigestEmailJob::KIND).should be_empty
        end
      end
    end

    it "includes the stale-instant safety net" do
      with_notification_config(digest_min_age_s: 0, instant_delay_s: 0) do
        with_db do |db|
          a = create_test_account(db)
          set_email_mode(db, a, "instant")
          Facet::Notification::Send.send(db, a, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
          db.exec("UPDATE notifications SET created_at = now() - interval '2 hours' WHERE account_id = $1", a)

          fresh = create_test_account(db, email: "fresh-#{unique_suffix}@example.com")
          set_email_mode(db, fresh, "instant")
          Facet::Notification::Send.send(db, fresh, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
        end

        Facet::Cron::NotificationEmailDigest.call

        with_db do |db|
          job_rows(db, Facet::Notification::DigestEmailJob::KIND).size.should eq(1)
        end
      end
    end

    it "marks everything skipped when the instance switch is off" do
      with_notification_config(enabled: false) do
        with_db do |db|
          a = create_test_account(db)
          set_email_mode(db, a, "digest")
          Facet::Notification::Send.send(db, a, "hr", "LeaveRequest", Facet::Util::ScriptHelpers.ulid, "k", "T")
        end

        Facet::Cron::NotificationEmailDigest.call

        with_db do |db|
          db.query_one("SELECT count(*) FROM notifications WHERE email_state = 'skipped'", as: Int64).should eq(1)
          job_rows(db, Facet::Notification::DigestEmailJob::KIND).should be_empty
        end
      end
    end
  end
end
