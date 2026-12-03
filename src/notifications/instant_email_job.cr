# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "../database"
require "../jobs/handler"
require "../emails/notification_instant_email"
require "./email_channel"

module Facet
  module Notification
    # Background handler for one instant notification email.
    #
    # Kind `notification_email`. Enqueued by `Send.send` when the recipient's
    # effective mode is `instant`, on the notification's own transaction (a
    # rolled-back mutation leaves neither the row nor the job). The job
    # fires after `notifications.email.instant_delay_s`, so a user who reads
    # the notification in-app within the grace window gets no email.
    #
    # ## At-most-once
    #
    # The claim is a conditional `UPDATE … WHERE email_state IS NULL AND
    # read_at IS NULL AND created_at > now() - max_age RETURNING …`, committed
    # before delivery. Two jobs racing the same row serialize on the row lock;
    # the loser's `RETURNING` is empty and it succeeds as a no-op. A crash
    # between the claim and the send loses that one email — accepted, and the
    # hourly sweep is the reconciliation path (§4.4 of the plan), not a DLQ.
    #
    # "Send time" means the moment the job claims the row, not the moment
    # the SMTP handshake completes.
    class InstantEmailJob < Jobs::Handler
      KIND = "notification_email"

      Log = ::Log.for("facet.notifications.instant_email_job")

      def self.default_max_attempts : Int32
        3
      end

      def self.default_backoff : Array(Int32)
        [60, 300, 1800]
      end

      def execute(job : Jobs::Job) : Jobs::Handler::Result
        notification_id = job.payload["notification_id"]?.try(&.as_s?)
        return no_op if notification_id.nil?

        Database.with_db(:read_write) do |db|
          claimed = claim(db, notification_id)
          return no_op if claimed.nil?

          mode = EmailChannel.mode(db, claimed.account_id)
          unless mode == Settings::Keys::EMAIL_MODE_INSTANT
            # The mode changed since enqueue: release the row so the sweep
            # handles it under the new mode (marking it skipped for `off`).
            release(db, notification_id)
            return no_op
          end

          account = EmailChannel.eligible_recipient(db, claimed.account_id)
          unless account
            mark_skipped(db, notification_id)
            return no_op
          end

          begin
            NotificationInstantEmail.build(
              account[:email],
              EmailChannel.language(db, claimed.account_id),
              claimed.title,
              claimed.body,
              EmailChannel.document_url(claimed.domain, claimed.doc_type, claimed.doc_id),
              EmailChannel.settings_url,
            ).deliver
          rescue ex
            # Delivery failed: put the row back so the retry (or the sweep)
            # can claim it again.
            release(db, notification_id)
            Log.warn { "Instant notification email #{notification_id} delivery failed: #{ex.message}" }
            return Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Failed, error: ex.message)
          end

          Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Succeeded)
        end
      end

      # One claimed row, as read back by the claim `RETURNING`.
      record Claimed,
        account_id : String,
        domain : String,
        doc_type : String,
        doc_id : String,
        title : String,
        body : String

      # Marks the row `sent` and returns it, or nil when it is not claimable
      # (already handled, read, or too old).
      private def claim(db : DB::Connection, notification_id : String) : Claimed?
        max_age_hours = Facet::Config.instance.notifications.max_age_hours
        db.query_one?(
          <<-SQL,
            UPDATE notifications
               SET email_state = 'sent', email_at = now()
             WHERE id = $1
               AND email_state IS NULL
               AND read_at IS NULL
               AND created_at > now() - ($2 * interval '1 hour')
            RETURNING account_id, domain, doc_type, doc_id, title, body
          SQL
          notification_id, max_age_hours,
        ) do |rs|
          Claimed.new(
            account_id: rs.read(String),
            domain: rs.read(String),
            doc_type: rs.read(String),
            doc_id: rs.read(String),
            title: rs.read(String),
            body: rs.read(String),
          )
        end
      end

      # Puts a claimed row back to pending so a retry can claim it.
      private def release(db : DB::Connection, notification_id : String) : Nil
        db.exec(
          "UPDATE notifications SET email_state = NULL, email_at = NULL WHERE id = $1",
          notification_id,
        )
      end

      # Marks a row permanently skipped (ineligible recipient).
      private def mark_skipped(db : DB::Connection, notification_id : String) : Nil
        db.exec(
          "UPDATE notifications SET email_state = 'skipped', email_at = now() WHERE id = $1",
          notification_id,
        )
      end

      private def no_op : Jobs::Handler::Result
        Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Succeeded)
      end
    end
  end
end
