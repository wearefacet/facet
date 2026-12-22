-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Index the live-row keyset order used by domain disposal row locks.
--
-- `Document::RowAccess.lock_domain_data_page` pages through live rows with
-- `ORDER BY doc_type COLLATE "C", id COLLATE "C"`. The `projections` primary
-- key uses the database default collation, so a non-C default collation
-- cannot serve that order and PostgreSQL rescans and sorts every page while
-- the row locks are held. This partial index matches the keyset order.

-- UP

CREATE INDEX idx_projections_live_lock_order
    ON projections (domain, doc_type COLLATE "C", id COLLATE "C")
    WHERE deleted_at IS NULL;

-- DOWN

DROP INDEX IF EXISTS idx_projections_live_lock_order;
