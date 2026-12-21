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
    # before `cutoff` (and not older than `max_age_hours`) for the account.
    # One token marks the claim. Only the newest `digest_max_items` full rows
    # and the scalar claimed total return to Crystal for the email.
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
          return no_op if claimed.total == 0

          account = EmailChannel.eligible_recipient(db, account_id)
          unless account
            mark_skipped(db, claimed.token)
            return no_op
          end

          items = claimed.rows.map do |row|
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
              claimed.total,
              EmailChannel.home_url,
              EmailChannel.settings_url,
            ).deliver
          rescue ex
            release(db, claimed.token)
            Log.warn { "Digest notification email for #{account_id} delivery failed: #{ex.message}" }
            return Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Failed, error: ex.message)
          end

          clear_claim_token(db, claimed.token)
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

      # The bounded rows and scalar total of one token-based claim.
      record ClaimResult,
        rows : Array(Claimed),
        total : Int32,
        token : String

      # Marks every claimable row `sent` with one token. The outer query
      # returns only the newest full rows that the email can render. The
      # window count keeps the total for every claimed row, including rows
      # beyond that limit.
      private def claim(db : DB::Connection, account_id : String, cutoff : Time) : ClaimResult
        config = Facet::Config.instance.notifications
        token = Random::Secure.hex(16)
        total = 0
        rows = db.query_all(
          <<-SQL,
            WITH claimed AS (
              UPDATE notifications
                 SET email_state = 'sent', email_at = now(), digest_claim_token = $4
               WHERE account_id = $1
                 AND email_state IS NULL
                 AND read_at IS NULL
                 AND created_at <= $2
                 AND created_at > now() - ($3 * interval '1 hour')
              RETURNING id, domain, doc_type, doc_id, title, body, created_at
            ), ranked AS (
              SELECT claimed.*,
                     ROW_NUMBER() OVER (ORDER BY created_at DESC, id DESC) AS row_num,
                     COUNT(*) OVER () AS claimed_total
                FROM claimed
            )
            SELECT id, domain, doc_type, doc_id, title, body, created_at, claimed_total
              FROM ranked
             WHERE row_num <= $5
             ORDER BY created_at DESC, id DESC
          SQL
          account_id, cutoff, config.max_age_hours, token, config.digest_max_items,
        ) do |rs|
          id = rs.read(String)
          domain = rs.read(String)
          doc_type = rs.read(String)
          doc_id = rs.read(String)
          title = rs.read(String)
          body = rs.read(String)
          created_at = rs.read(Time)
          total = rs.read(Int64).to_i32
          Claimed.new(
            id: id,
            domain: domain,
            doc_type: doc_type,
            doc_id: doc_id,
            title: title,
            body: body,
            created_at: created_at,
          )
        end
        ClaimResult.new(rows: rows, total: total, token: token)
      end

      private def release(db : DB::Connection, token : String) : Nil
        db.exec(
          "UPDATE notifications
              SET email_state = NULL, email_at = NULL, digest_claim_token = NULL
            WHERE digest_claim_token = $1",
          token,
        )
      end

      private def mark_skipped(db : DB::Connection, token : String) : Nil
        db.exec(
          "UPDATE notifications
              SET email_state = 'skipped', email_at = now(), digest_claim_token = NULL
            WHERE digest_claim_token = $1",
          token,
        )
      end

      private def clear_claim_token(db : DB::Connection, token : String) : Nil
        db.exec(
          "UPDATE notifications SET digest_claim_token = NULL WHERE digest_claim_token = $1",
          token,
        )
      end

      private def no_op : Jobs::Handler::Result
        Jobs::Handler::Result.new(status: Jobs::Handler::Kind::Succeeded)
      end
    end
  end
end
