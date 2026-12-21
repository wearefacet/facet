# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "json"
require "../database"
require "../config"
require "../util/script_helpers"
require "../jobs/queries"
require "./pass"
require "../notifications/email_channel"
require "../notifications/digest_email_job"

module Facet
  module Cron
    # The hourly notification email sweep.
    #
    # Task id `notifications.email_digest`. The cron does not send email
    # itself — it cleans up unclaimable rows, then fans out one
    # `notification_digest` job per account with a pending backlog. Keeping
    # SMTP off the cron fiber and spreading the sends across instances is
    # the same pattern `WebhookReconcile` uses for delivery jobs.
    #
    # ## Algorithm
    #
    # 1. Cleanup in batches of `BATCH_SIZE` rows: mark `skipped` every
    #    pending row that is read, older than `max_age_hours`, or owned by an
    #    `off`-mode account (or every row when the instance switch is off).
    # 2. Select accounts with pending, unread rows at or before
    #    `now() - digest_min_age_s`, in `digest` mode — plus `instant`-mode
    #    accounts holding a row older than `instant_delay_s + 1h` (the
    #    safety net for an instant job that died; those rows go out as a
    #    digest).
    # 3. Enqueue one `notification_digest` job per account, payload
    #    `{account_id, cutoff}`. No dedupe — the job's claim makes a
    #    duplicate a no-op.
    class NotificationEmailDigest
      Log = ::Log.for("facet.cron.notification_email_digest")

      # The maximum number of ids per cleanup UPDATE. Caps the `ANY($1)`
      # array size, the same rule `TombstoneContentPrune` follows.
      BATCH_SIZE = 1000

      # Runs one sweep pass.
      def self.call : Nil
        Cron.run_pass("Notification email digest", log_zero: false) do |db|
          cleanup(db)
          enqueue_digests(db)
        end
      end

      # ── Step 1: cleanup ─────────────────────────────────────────────────

      private def self.cleanup(db : DB::Connection) : Int32
        touched = 0
        loop do
          batch = cleanup_batch(db)
          touched += batch
          break if batch < BATCH_SIZE
        end
        touched
      end

      # Marks one batch of unclaimable pending rows `skipped`. Returns the
      # count. Bounded by `BATCH_SIZE` so the hourly pass never holds a long
      # lock over a large backlog (an account switching to `off` after
      # accruing thousands of rows).
      private def self.cleanup_batch(db : DB::Connection) : Int32
        config = Facet::Config.instance.notifications
        unless config.enabled
          return db.exec(
            "UPDATE notifications SET email_state = 'skipped', email_at = now() " \
            "WHERE id IN (SELECT id FROM notifications WHERE email_state IS NULL LIMIT $1)",
            BATCH_SIZE,
          ).rows_affected.to_i32
        end

        db.exec(
          <<-SQL,
            UPDATE notifications SET email_state = 'skipped', email_at = now()
             WHERE id IN (
               SELECT n.id FROM notifications n
                WHERE n.email_state IS NULL
                  AND (
                    n.read_at IS NOT NULL
                    OR n.created_at <= now() - ($1 * interval '1 hour')
                    OR EXISTS (
                      SELECT 1 FROM account_settings s
                       WHERE s.account_id = n.account_id
                         AND s.app = 'notifications'
                         AND s.key = 'email'
                         AND s.value = to_jsonb('off'::text)
                    )
                  )
                LIMIT $2
             )
          SQL
          config.max_age_hours, BATCH_SIZE,
        ).rows_affected.to_i32
      end

      # ── Step 2 + 3: select accounts, enqueue one job each ───────────────

      private def self.enqueue_digests(db : DB::Connection) : Int32
        config = Facet::Config.instance.notifications
        return 0 unless config.enabled

        now = Time.utc
        cutoff = now - config.digest_min_age_s.seconds
        # The safety-net threshold for instant-mode rows: an instant job that
        # never sent leaves a pending row; once it is older than the delay
        # plus an hour, the digest claims it.
        stale_instant = now - (config.instant_delay_s + 3600).seconds

        enqueued = 0
        cursor = nil.as(String?)
        loop do
          accounts = select_accounts(db, cutoff, stale_instant, cursor)
          break if accounts.empty?

          accounts.each do |account_id|
            Jobs::Queries.insert(
              db, Util::ScriptHelpers.ulid, Notification::DigestEmailJob::KIND,
              JSON::Any.new({
                "account_id" => JSON::Any.new(account_id),
                "cutoff"     => JSON::Any.new(cutoff.to_rfc3339),
              } of String => JSON::Any),
              max_attempts: Notification::DigestEmailJob.default_max_attempts,
              backoff: Notification::DigestEmailJob.default_backoff,
            )
          end
          enqueued += accounts.size
          cursor = accounts.last
          break if accounts.size < BATCH_SIZE
        end
        enqueued
      end

      # Accounts with a pending, unread backlog that the digest may claim:
      # `digest` mode (or no row), with a row at or before `cutoff`; or
      # `instant` mode with a row at or before `stale_instant`.
      private def self.select_accounts(
        db : DB::Connection,
        cutoff : Time,
        stale_instant : Time,
        cursor : String?,
      ) : Array(String)
        db.query_all(
          <<-SQL,
            SELECT n.account_id
              FROM notifications n
              LEFT JOIN account_settings s
                ON s.account_id = n.account_id AND s.app = 'notifications' AND s.key = 'email'
             WHERE n.email_state IS NULL
               AND n.read_at IS NULL
               AND n.account_id > COALESCE($3::text, '')
               AND (
                 (
                   COALESCE(s.value, to_jsonb('digest'::text)) = to_jsonb('digest'::text)
                   AND n.created_at <= $1
                 )
                 OR (
                   s.value = to_jsonb('instant'::text)
                   AND n.created_at <= $2
                 )
               )
             GROUP BY n.account_id
             ORDER BY n.account_id
             LIMIT $4
          SQL
          cutoff, stale_instant, cursor, BATCH_SIZE, as: String)
      end
    end
  end
end
