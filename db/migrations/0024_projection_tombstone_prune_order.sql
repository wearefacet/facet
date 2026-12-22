-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Index the tombstone keyset order used by `Cron::TombstoneContentPrune`.
--
-- The prune locks a batch of expired tombstones with
-- `ORDER BY domain COLLATE "C", doc_type COLLATE "C", id COLLATE "C"` and
-- `FOR UPDATE`, matching the byte order every row-lock path uses
-- (`Document::RowAccess.lock_key_batch` / `lock_row_batch` /
-- `lock_domain_data_page`). Without a supporting index the batch sorts every
-- matching tombstone on each pass, and a non-C default collation would order
-- the locks differently from the row-lock paths. This partial index matches
-- the keyset order. Migration 0023 indexes the live-row order; tombstones
-- need their own partial index because that one is `WHERE deleted_at IS NULL`.

-- UP

CREATE INDEX idx_projections_tombstone_prune_order
    ON projections (domain COLLATE "C", doc_type COLLATE "C", id COLLATE "C")
    WHERE deleted_at IS NOT NULL;

-- DOWN

DROP INDEX IF EXISTS idx_projections_tombstone_prune_order;
