-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Origin app of a notification (Release 1.0).
--
-- `app_id` names the `app.App` whose token (OAuth app token or app-owned API
-- key) produced the notification. `NULL` means the notification came from
-- Facet itself — a browser session, MCP, a personal API key, or an internal
-- write. The distinction the store must answer is **app vs. Facet**, so a
-- single nullable column carries it: an app can later list its own
-- notifications with `WHERE app_id = $1` on an index, not a JSONB scan.
--
-- The value is the bare `app.App` id, not a qualified reference. No FK: the
-- store is a standalone side table (same rule as `account_id`).
-- UP
ALTER TABLE notifications ADD COLUMN app_id text;

CREATE INDEX notifications_app_idx
  ON notifications (app_id, created_at DESC, id DESC)
  WHERE app_id IS NOT NULL;

-- DOWN
DROP INDEX IF EXISTS notifications_app_idx;
ALTER TABLE notifications DROP COLUMN IF EXISTS app_id;
