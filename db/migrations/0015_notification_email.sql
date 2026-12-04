-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Email delivery state for the notification store.
--
-- A notification today lives in-app only (bell, badge, WebSocket feed).
-- This migration adds the two columns the email channel reads and writes:
--
--   * `email_state` — NULL means pending (no email decision taken yet);
--     `'sent'` means a job claimed the row and is delivering it; `'skipped'`
--     means the row will never be emailed (read, too old, disabled account,
--     or email switched off).
--   * `email_at` — when `email_state` was set. Observability only; no reader
--     depends on it for correctness.
--
-- Delivery is at-most-once by decision. A lost email is acceptable; a
-- duplicate or a storm is not. The claim is a conditional `UPDATE … WHERE
-- email_state IS NULL`, so two jobs racing the same row serialize on the row
-- lock and only the first writes `sent`. The hourly sweep reconciles rows
-- left `NULL` (a job that died, a mode flip).
--
-- Existing rows must never be emailed: the first digest after the upgrade
-- would otherwise mail the whole unread history. The backfill below marks
-- every pre-existing row `skipped`.
--
-- Timezone rule (project-wide): every timestamp column is `timestamp`
-- (without time zone) and stores UTC. The PG session `TimeZone` is pinned
-- to UTC at `Database.init`, so `now()` defaults and text casts are always
-- interpreted as UTC. Do NOT use `timestamptz` here. See
-- `doc/backend/workflow.md` → Time / Timezone.

-- UP
ALTER TABLE notifications
  ADD COLUMN email_state varchar(16),
  ADD COLUMN email_at    timestamp;

-- Existing rows are handled already: never email history accrued before
-- the channel existed.
UPDATE notifications SET email_state = 'skipped', email_at = now();

-- The sweep and both jobs scan for pending rows per account. Partial on
-- `email_state IS NULL`, so the index holds only the backlog.
CREATE INDEX notifications_email_pending_idx
  ON notifications (account_id, created_at)
  WHERE email_state IS NULL;

-- DOWN
DROP INDEX IF EXISTS notifications_email_pending_idx;
ALTER TABLE notifications
  DROP COLUMN IF EXISTS email_at,
  DROP COLUMN IF EXISTS email_state;
