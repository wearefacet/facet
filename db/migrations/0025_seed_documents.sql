-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Ledger of the seed corpus documents the seed reconcile last applied.
--
-- One row per seed document of a directory the reconcile keeps in step with
-- the corpus (`Facet::Doctype::Seed.replace_seed_documents`, today
-- `core.DocumentView`). `seed_hash` is the SHA-256 of the key-sorted JSON
-- of the seed content the reconcile last applied, or the baseline derived
-- from the row's seed `create` mutation when the row predates the ledger.
-- A release that changes a seed entry changes its hash: the next reconcile
-- replaces the stored row even when a user edited it. When the hash matches,
-- the reconcile is a no-op and user edits survive restarts.
--
-- The row cascades with its projection row (a hard delete drops it). A
-- tombstone never gets a ledger write: a deleted seed document stays
-- deleted.

-- UP

CREATE TABLE seed_documents (
  domain     text      NOT NULL,
  doc_type   text      NOT NULL,
  doc_id     text      NOT NULL,
  seed_hash  text      NOT NULL,
  applied_at timestamp NOT NULL DEFAULT now(),
  PRIMARY KEY (domain, doc_type, doc_id),
  FOREIGN KEY (domain, doc_type, doc_id)
    REFERENCES projections (domain, doc_type, id) ON DELETE CASCADE
);

-- DOWN

DROP TABLE seed_documents;
