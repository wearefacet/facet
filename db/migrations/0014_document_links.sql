-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Document links table — the inverse of `projections.links`.
--
-- `projections.links` stays the outbound list: the canonical `urn:facet:…`
-- URNs a document references, computed in Crystal from the post-mutation
-- content (see `doc/backend/links.md`). `Document::Resolve` and
-- `Document::List` read it. This migration adds a normalized table beside
-- it so the inverse query ("which documents point at X?") visits only the
-- doctypes that actually reference the target.
--
-- The former partial GIN index `idx_projections_links_gin` served the
-- inverse query with one scoped `links @> needle` scan per readable
-- doctype. PostgreSQL misestimates the `doctype × links` correlation and
-- falls back to a primary-key walk over the whole doctype when it holds
-- no referrer — about 380 ms per doctype on a 6 M-row bench. The table
-- answers the same question by target first: `target` is the leading
-- primary-key column, so the query touches only the rows that reference
-- the target, then the referrer rows by primary key.
--
-- ## Synchronization
--
-- A single `AFTER INSERT OR UPDATE OF links, deleted_at` trigger on
-- `projections` keeps the table in sync. It must be on `projections`, not
-- inside `projection_from_*`: the write-time coalescing path in
-- `src/document/coalesce.cr` bypasses the mutation triggers and advances
-- the projection with a plain `UPDATE`. Every writer of `links` or
-- `deleted_at` reaches the table through this trigger:
--
--   * `projection_from_create` / `_update` / `_snapshot` — the mutation
--     trigger paths.
--   * `Document::Coalesce.insert_coalesced_update` — the manual advance.
--   * `projection_from_delete` and every soft-delete sweep
--     (`Domain::Scratch.dispose!`, the dev watcher) — they set
--     `deleted_at`, which drops the row's links.
--   * `Cron::TombstoneContentPrune` — it clears `links` to `[]`.
--
-- A tombstone keeps `projections.links` (payload retention, see
-- `doc/backend/mutation.md` → Tombstone content retention) but carries no
-- `document_links` row: a deleted document is not a live referrer.
--
-- ## Backfill
--
-- The same migration backfills the table from the existing live rows. The
-- `CREATE TABLE` above takes `ACCESS EXCLUSIVE` on `projections`, and the
-- lock is held for the rest of the migration transaction, so the backfill
-- reads a stable snapshot — no row can change between the backfill and the
-- index drop below.

-- UP

-- ---------------------------------------------------------------------------
-- 1. The link table
-- ---------------------------------------------------------------------------

-- One row per (target URN, source document). `target` is the exact string
-- stored in `projections.links` — a `?state=`-pinned URN is a distinct
-- target, exactly as it is a distinct link.
CREATE TABLE document_links (
    target      text         NOT NULL,
    src_domain  varchar(128) NOT NULL,
    src_doctype varchar(128) NOT NULL,
    src_id      text         NOT NULL,
    PRIMARY KEY (target, src_domain, src_doctype, src_id),
    -- A hard delete of a projection row removes its link rows. The
    -- application only soft-deletes today; this is the cascade for a
    -- future purge and a guard against orphan rows.
    FOREIGN KEY (src_domain, src_doctype, src_id)
        REFERENCES projections (domain, doc_type, id) ON DELETE CASCADE
);

-- The trigger's delete side: "drop every link row of this source row".
-- The primary key leads with `target`, so this direction needs its own
-- index.
CREATE INDEX idx_document_links_src ON document_links (src_domain, src_doctype, src_id);

-- ---------------------------------------------------------------------------
-- 2. Synchronization trigger on projections
-- ---------------------------------------------------------------------------

-- Replaces the source row's link set with the one derived from
-- `NEW.links`, or removes it when the row is a tombstone. The
-- `UPDATE OF links, deleted_at` clause on the trigger limits firing to
-- the updates that can change the set; a same-value update still runs the
-- delete-and-reinsert, which is cheap and self-healing (a reproject or a
-- repaired row rebuilds a drifted table without a special path).
CREATE OR REPLACE FUNCTION sync_document_links()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    DELETE FROM document_links
     WHERE src_domain  = NEW.domain
       AND src_doctype = NEW.doc_type
       AND src_id      = NEW.id;

    IF NEW.deleted_at IS NOT NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO document_links (target, src_domain, src_doctype, src_id)
    SELECT DISTINCT t.urn, NEW.domain, NEW.doc_type, NEW.id
      FROM jsonb_array_elements_text(NEW.links) AS t(urn)
    ON CONFLICT DO NOTHING;

    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_sync_document_links
    AFTER INSERT OR UPDATE OF links, deleted_at ON projections
    FOR EACH ROW
    EXECUTE FUNCTION sync_document_links();

-- ---------------------------------------------------------------------------
-- 3. Backfill from the live rows
-- ---------------------------------------------------------------------------

-- `CREATE TRIGGER` above does not fire for the rows that already exist;
-- this statement seeds them. `deleted_at IS NULL` mirrors the trigger: a
-- tombstone keeps its `links` payload but is not a live referrer.
INSERT INTO document_links (target, src_domain, src_doctype, src_id)
SELECT DISTINCT t.urn, p.domain, p.doc_type, p.id
  FROM projections p,
       LATERAL jsonb_array_elements_text(p.links) AS t(urn)
 WHERE p.deleted_at IS NULL
ON CONFLICT DO NOTHING;

-- ---------------------------------------------------------------------------
-- 4. Drop the GIN index, add the correlation statistics
-- ---------------------------------------------------------------------------

-- The table replaces this index. Nothing else in the application queries
-- `links @>` (the only reader was `Document::Backrefs`).
DROP INDEX IF EXISTS idx_projections_links_gin;

-- `Document::List` and the ETag read scope by `(domain, doc_type)`; the
-- planner otherwise treats the two columns as independent and
-- misestimates a doctype that holds few rows of one domain. The extended
-- statistics give it the dependency.
CREATE STATISTICS projections_domain_doctype (dependencies) ON domain, doc_type FROM projections;

ANALYZE projections;

-- DOWN

DROP STATISTICS IF EXISTS projections_domain_doctype;

-- Restore the index the UP section dropped. It is partial on
-- `deleted_at IS NULL`, same as migration 0001 declared it.
CREATE INDEX IF NOT EXISTS idx_projections_links_gin
  ON projections USING gin (links jsonb_path_ops)
  WHERE deleted_at IS NULL;

DROP TRIGGER IF EXISTS trg_sync_document_links ON projections;
DROP FUNCTION IF EXISTS sync_document_links();
DROP TABLE IF EXISTS document_links;
