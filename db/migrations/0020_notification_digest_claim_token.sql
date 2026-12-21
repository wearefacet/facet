-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Bounded digest email claims.
--
-- One digest job stamps the same random token on every row in its set-based
-- claim. The job reads only the rows it will render, plus the scalar claimed
-- total. Delivery, release, and skip paths use the token instead of an array
-- of every claimed id. Terminal paths clear the token, so the partial index
-- holds only active or interrupted claims.

-- UP

ALTER TABLE notifications
  ADD COLUMN digest_claim_token text;

CREATE INDEX notifications_digest_claim_token_idx
  ON notifications (digest_claim_token)
  WHERE digest_claim_token IS NOT NULL;

-- DOWN

DROP INDEX IF EXISTS notifications_digest_claim_token_idx;
ALTER TABLE notifications
  DROP COLUMN IF EXISTS digest_claim_token;
