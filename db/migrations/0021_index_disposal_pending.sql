-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Durable marker for deferred domain index disposal.
--
-- A domain teardown claims its `doctype_indexes` rows inside the disposal
-- transaction, then drops the physical indexes after commit. The flag
-- survives a process stop or a failed drop, so `index:retry` can finish the
-- disposal without removing an index that a new definition revived.

-- UP

ALTER TABLE doctype_indexes
  ADD COLUMN disposal_pending boolean NOT NULL DEFAULT false;

-- DOWN

ALTER TABLE doctype_indexes
  DROP COLUMN IF EXISTS disposal_pending;
