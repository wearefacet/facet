# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "../database"
require "../jobs/handler"
require "../emails/notification_digest_email"
require "./email_channel"

module Facet
  module Notification
    # Background handler for one per-account digest email.
    #
    # Kind `notification_digest`. Fanned out by `Cron::NotificationEmailDigest`
    # with `{account_id, cutoff}`. Claims every pending, unread row at or
    # before `cutoff` (and not older than `max_age_hours`) for the account,
    # then renders one email with up to `digest_max_items` rows.
    #
    # ## At-most-once
    #
    # The claim is one `UPDATE … RETURNING`, committed before delivery — the
    # same rule as `InstantEmailJob`. A duplicate job for the same account
    # (the cron does not dedupe) finds no pending row and succeeds as a
    # no-op. A crash between claim and send loses that digest; the next
    # hourly run is the reconciliation path.
    class DigestEmailJob < Jobs::Handler
      KIND = "notification_digest"

      Log = ::Log.for("facet.notifications.digest_email_job")

      def self.default_max_attempts : Int32
        3
      end

      def self.default_backoff : Array(Int32)
        [60, 300, 1800]
      end

      def execute(job : Jobs::Job) : Jobs::Handler::Result
        account_id = job.payload["account_id"]?.try(&.as_s?)
        cutoff_raw = job.payload["cutoff"]?.try(&.as_s?)
        return no_op if account_id.nil? || cutoff_raw.nil?

        cutoff = Time.parse_rfc3339(cutoff_raw)

        Database.with_db(:read_write) do |db|
          claimed = claim(db, account_id, cutoff)
          return no_op if claimed.empty?

          account = EmailChannel.eligible_recipient(db, account_id)
          unless account
            mark_skipped(db, claimed.map(&.id))
            return no_op
          end

          max_items = Facet::Config.instance.notifications.digest_max_items
          shown = claimed.first(max_items)
          items = shown.map do |row|
            NotificationEmailItem.new(
              title: row.title,
              excerpt: NotificationEmail.excerpt(row.body),
              doctype_label: EmailChannel.doctype_label(db, row.domain, row.doc_type),
              url: EmailChannel.document_url(row.domain, row.doc_type, row.doc_id),
              created_at: row.created_at,
            )
          end

          begin
            NotificationDigestEmail.build(
              account[:email],
              EmailChannel.language(db, account_id),
              items,
              claimed.size,
              EmailChannel.home_url,
              EmailChannel.settings_url,
            ).deliver
          rescue ex
            release(db, claimed.map(&.id))
            Log.warn { "Digest notification email for #{account_id} delivery failed: #{ex.message}" }
            return Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Failed, error: ex.message)
          end

          Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Succeeded)
        end
      end

      # One claimed row.
      record Claimed,
        id : String,
        domain : String,
        doc_type : String,
        doc_id : String,
        title : String,
        body : String,
        created_at : Time

      # Marks every claimable row `sent` and returns them (newest first).
      # PostgreSQL forbids `ORDER BY` on an `UPDATE … RETURNING`, so the
      # claim is a CTE: select the ids, update them, then read the rows back
      # in order.
      private def claim(db : DB::Connection, account_id : String, cutoff : Time) : Array(Claimed)
        max_age_hours = Facet::Config.instance.notifications.max_age_hours
        db.query_all(
          <<-SQL,
            WITH claimed AS (
              UPDATE notifications
                 SET email_state = 'sent', email_at = now()
               WHERE account_id = $1
                 AND email_state IS NULL
                 AND read_at IS NULL
                 AND created_at <= $2
                 AND created_at > now() - ($3 * interval '1 hour')
              RETURNING id, domain, doc_type, doc_id, title, body, created_at
            )
            SELECT id, domain, doc_type, doc_id, title, body, created_at
              FROM claimed
             ORDER BY created_at DESC
          SQL
          account_id, cutoff, max_age_hours,
        ) do |rs|
          Claimed.new(
            id: rs.read(String),
            domain: rs.read(String),
            doc_type: rs.read(String),
            doc_id: rs.read(String),
            title: rs.read(String),
            body: rs.read(String),
            created_at: rs.read(Time),
          )
        end
      end

      private def release(db : DB::Connection, ids : Array(String)) : Nil
        return if ids.empty?
        db.exec(
          "UPDATE notifications SET email_state = NULL, email_at = NULL WHERE id = ANY($1)",
          ids,
        )
      end

      private def mark_skipped(db : DB::Connection, ids : Array(String)) : Nil
        return if ids.empty?
        db.exec(
          "UPDATE notifications SET email_state = 'skipped', email_at = now() WHERE id = ANY($1)",
          ids,
        )
      end

      private def no_op : Jobs::Handler::Result
        Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Succeeded)
      end
    end
  end
end
