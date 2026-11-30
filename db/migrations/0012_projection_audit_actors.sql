-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Projection audit actors.
--
-- Every projection row now carries the identity of the account that created
-- it and the identity of the account that wrote it last:
--
--   * `created_by`       — the `actioner_id` of the FIRST `create` mutation
--                          of the document's current lifecycle.
--   * `last_updated_by`  — the `actioner_id` of the most recent mutation
--                          (create, update, delete or snapshot).
--
-- Both columns are NULLABLE. A NULL means "system": the write was not
-- attributable to a signed-in account — a seed (`actioner_id = 'system'`),
-- a machine principal (`system:rollback`, `system:migration`, …), or a row
-- that predates this migration and has no mutation history left. The
-- application resolves a NULL to the system label; the column is never a
-- placeholder for an unknown human.
--
-- The values mirror `mutations.actioner_id` — the same actor the audit log
-- names. They are denormalized onto the projection so a collection listing
-- can show and filter them without a join or a replay.

-- UP

-- ---------------------------------------------------------------------------
-- 1. Columns
-- ---------------------------------------------------------------------------

-- Nullable on purpose (NULL = system, see the header). No default: a write
-- that does not stamp the column stays system, which is the truthful answer
-- for the rows this migration cannot attribute.
ALTER TABLE projections ADD COLUMN created_by      text;
ALTER TABLE projections ADD COLUMN last_updated_by text;

-- ---------------------------------------------------------------------------
-- 2. Backfill from the mutation log
-- ---------------------------------------------------------------------------
--
-- `mutations` is append-only and carries every write, so the actors are
-- recoverable for every row whose history is still inside the retention
-- window (`mutations.retention_days`, compaction keeps one synthetic
-- snapshot at the cut). Compaction and coalescing never change an actor:
-- a coalesced update folds same-actor writes, and the compaction snapshot
-- keeps the cut row's provenance — so `last_updated_by` is exact whenever
-- any mutation of the row survives.
--
-- `created_by` reads the first `create` mutation (lowest `idx`) of the
-- current lifecycle. A document resurrected after a soft-delete has a
-- second `create` at a higher `idx`; the first one names the original
-- creator, which is the same "creation" the projection's `created_at`
-- carries on its fresh lifecycle. When no `create` survives (history
-- compacted past the first lifecycle) the column stays NULL — system.
--
-- A machine principal is stamped verbatim here; the read path maps it to
-- the system label, the same way the audit log renders `system:rollback`.

UPDATE projections p
SET created_by = src.actioner_id
FROM (
    SELECT DISTINCT ON (domain, doc_type, doc_id)
           domain, doc_type, doc_id, actioner_id
    FROM mutations
    WHERE action = 'create'
    ORDER BY domain, doc_type, doc_id, idx ASC
) src
WHERE p.domain = src.domain
  AND p.doc_type = src.doc_type
  AND p.id = src.doc_id;

UPDATE projections p
SET last_updated_by = src.actioner_id
FROM (
    SELECT DISTINCT ON (domain, doc_type, doc_id)
           domain, doc_type, doc_id, actioner_id
    FROM mutations
    ORDER BY domain, doc_type, doc_id, idx DESC
) src
WHERE p.domain = src.domain
  AND p.doc_type = src.doc_type
  AND p.id = src.doc_id;

-- ---------------------------------------------------------------------------
-- 3. Indexes
-- ---------------------------------------------------------------------------
--
-- The twin of `idx_projections_doctype_created_at` / `_updated_at`: the
-- listing sorts and filters these columns per doctype. A btree over the
-- actor id serves equality and a range scan; NULLs (system) sort with the
-- column default.
CREATE INDEX idx_projections_doctype_created_by
    ON projections (domain, doc_type, created_by);

CREATE INDEX idx_projections_doctype_last_updated_by
    ON projections (domain, doc_type, last_updated_by);

-- ---------------------------------------------------------------------------
-- 4. Projection triggers — maintain the actor columns
-- ---------------------------------------------------------------------------
--
-- The sub-functions are redefined in full (CREATE OR REPLACE) so every write
-- door stamps the columns in the same transaction as the content:
--
--   * create   — both columns take the creating mutation's `actioner_id`.
--                The resurrection branch (create over a tombstone) resets
--                them like the other lifecycle columns.
--   * update   — `last_updated_by` takes the mutation's `actioner_id`;
--                `created_by` is untouched.
--   * delete   — `last_updated_by` takes the mutation's `actioner_id`; the
--                tombstone keeps its creator, like `created_at`.
--   * snapshot — `last_updated_by` takes the mutation's `actioner_id`; a
--                fresh insert (rollback of a pruned row) leaves `created_by`
--                NULL (system) — the snapshot payload has no creator field.
--
-- The bodies below are identical to the 0001 versions plus the actor
-- columns; no other behaviour changes.

CREATE OR REPLACE FUNCTION projection_from_create(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    resolved_content jsonb;
    resolved_meta    jsonb;
    search_value     text;
    links_value      jsonb;
    display_name_val text;
BEGIN
    resolved_content := COALESCE(mutation.arguments->'content', '{}'::jsonb);
    resolved_meta    := COALESCE(mutation.arguments->'meta', '{}'::jsonb);
    search_value     := NULLIF(current_setting('harness.mutation_search', true), '');
    links_value      := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val := COALESCE(NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    INSERT INTO projections (domain, doc_type, id, content, version, links, meta, state, search, display_name, deleted_at, updated_at, created_at, created_by, last_updated_by)
    VALUES (
        mutation.domain,
        mutation.doc_type,
        mutation.doc_id,
        resolved_content,
        1,
        links_value,
        resolved_meta,
        mutation.id,
        search_value,
        display_name_val,
        NULL,
        mutation.emitted_at,
        mutation.emitted_at,
        mutation.actioner_id,
        mutation.actioner_id
    )
    ON CONFLICT (domain, doc_type, id) DO UPDATE SET
        content         = EXCLUDED.content,
        version         = 1,
        links           = EXCLUDED.links,
        meta            = EXCLUDED.meta,
        state           = EXCLUDED.state,
        search          = EXCLUDED.search,
        display_name    = EXCLUDED.display_name,
        deleted_at      = NULL,
        updated_at      = EXCLUDED.updated_at,
        created_at      = EXCLUDED.created_at,
        created_by      = EXCLUDED.created_by,
        last_updated_by = EXCLUDED.last_updated_by;
END;
$$;

CREATE OR REPLACE FUNCTION projection_from_update(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    updated_content jsonb;
    search_value    text;
    links_value     jsonb;
    display_name_val text;
BEGIN
    -- Apply the diff to get the new content
    updated_content := jsonb_apply_diff(
        (SELECT content FROM projections WHERE domain = mutation.domain AND doc_type = mutation.doc_type AND id = mutation.doc_id),
        COALESCE(mutation.arguments->'diff', '{}'::jsonb)
    );
    search_value  := NULLIF(current_setting('harness.mutation_search', true), '');
    links_value   := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val := COALESCE(NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    UPDATE projections
    SET
        content         = updated_content,
        meta            = jsonb_apply_diff(meta,   COALESCE(mutation.arguments->'meta_diff', '{}'::jsonb)),
        links           = links_value,
        state           = mutation.id,
        search          = search_value,
        display_name    = display_name_val,
        updated_at      = mutation.emitted_at,
        last_updated_by = mutation.actioner_id
    WHERE domain = mutation.domain
      AND doc_type = mutation.doc_type
      AND id = mutation.doc_id;
END;
$$;

CREATE OR REPLACE FUNCTION projection_from_delete(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE projections
    SET
        state           = mutation.id,
        deleted_at      = mutation.emitted_at,
        updated_at      = mutation.emitted_at,
        last_updated_by = mutation.actioner_id
    WHERE domain = mutation.domain
      AND doc_type = mutation.doc_type
      AND id = mutation.doc_id;
END;
$$;

CREATE OR REPLACE FUNCTION projection_from_snapshot(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    resolved_version       int;
    resolved_content       jsonb;
    resolved_meta          jsonb;
    resolved_created_at    timestamp;
    search_value           text;
    links_value            jsonb;
    display_name_val       text;
BEGIN
    resolved_content    := COALESCE(mutation.arguments->'content', '{}'::jsonb);
    resolved_version    := COALESCE((mutation.arguments->>'version')::int, 1);
    resolved_meta       := COALESCE(mutation.arguments->'meta', '{}'::jsonb);
    resolved_created_at := COALESCE((mutation.arguments->>'created_at')::timestamp, mutation.emitted_at);
    search_value        := NULLIF(current_setting('harness.mutation_search', true), '');
    links_value         := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val    := COALESCE(NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    INSERT INTO projections (domain, doc_type, id, content, version, links, meta, state, search, display_name, deleted_at, updated_at, created_at, last_updated_by)
    VALUES (
        mutation.domain,
        mutation.doc_type,
        mutation.doc_id,
        resolved_content,
        resolved_version,
        links_value,
        resolved_meta,
        mutation.id,
        search_value,
        display_name_val,
        NULL,
        mutation.emitted_at,
        resolved_created_at,
        mutation.actioner_id
    )
    ON CONFLICT (domain, doc_type, id) DO UPDATE SET
        content         = resolved_content,
        version         = GREATEST(projections.version, resolved_version),
        links           = links_value,
        meta            = resolved_meta,
        state           = mutation.id,
        search          = search_value,
        display_name    = display_name_val,
        deleted_at      = NULL,
        updated_at      = mutation.emitted_at,
        last_updated_by = mutation.actioner_id;
END;
$$;

-- DOWN

-- Restore the 0001 trigger bodies first: they must stop referencing the
-- actor columns before the columns drop.

CREATE OR REPLACE FUNCTION projection_from_create(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    resolved_content jsonb;
    resolved_meta    jsonb;
    search_value     text;
    links_value      jsonb;
    display_name_val text;
BEGIN
    resolved_content := COALESCE(mutation.arguments->'content', '{}'::jsonb);
    resolved_meta    := COALESCE(mutation.arguments->'meta', '{}'::jsonb);
    search_value     := NULLIF(current_setting('harness.mutation_search', true), '');
    links_value      := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val := COALESCE(NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    INSERT INTO projections (domain, doc_type, id, content, version, links, meta, state, search, display_name, deleted_at, updated_at, created_at)
    VALUES (
        mutation.domain,
        mutation.doc_type,
        mutation.doc_id,
        resolved_content,
        1,
        links_value,
        resolved_meta,
        mutation.id,
        search_value,
        display_name_val,
        NULL,
        mutation.emitted_at,
        mutation.emitted_at
    )
    ON CONFLICT (domain, doc_type, id) DO UPDATE SET
        content      = EXCLUDED.content,
        version      = 1,
        links        = EXCLUDED.links,
        meta         = EXCLUDED.meta,
        state        = EXCLUDED.state,
        search       = EXCLUDED.search,
        display_name = EXCLUDED.display_name,
        deleted_at   = NULL,
        updated_at   = EXCLUDED.updated_at,
        created_at   = EXCLUDED.created_at;
END;
$$;

CREATE OR REPLACE FUNCTION projection_from_update(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    updated_content jsonb;
    search_value    text;
    links_value     jsonb;
    display_name_val text;
BEGIN
    updated_content := jsonb_apply_diff(
        (SELECT content FROM projections WHERE domain = mutation.domain AND doc_type = mutation.doc_type AND id = mutation.doc_id),
        COALESCE(mutation.arguments->'diff', '{}'::jsonb)
    );
    search_value  := NULLIF(current_setting('harness.mutation_search', true), '');
    links_value   := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val := COALESCE(NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    UPDATE projections
    SET
        content      = updated_content,
        meta         = jsonb_apply_diff(meta,   COALESCE(mutation.arguments->'meta_diff', '{}'::jsonb)),
        links        = links_value,
        state        = mutation.id,
        search       = search_value,
        display_name = display_name_val,
        updated_at   = mutation.emitted_at
    WHERE domain = mutation.domain
      AND doc_type = mutation.doc_type
      AND id = mutation.doc_id;
END;
$$;

CREATE OR REPLACE FUNCTION projection_from_delete(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE projections
    SET
        state      = mutation.id,
        deleted_at = mutation.emitted_at,
        updated_at = mutation.emitted_at
    WHERE domain = mutation.domain
      AND doc_type = mutation.doc_type
      AND id = mutation.doc_id;
END;
$$;

CREATE OR REPLACE FUNCTION projection_from_snapshot(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    resolved_version       int;
    resolved_content       jsonb;
    resolved_meta          jsonb;
    resolved_created_at    timestamp;
    search_value           text;
    links_value            jsonb;
    display_name_val       text;
BEGIN
    resolved_content    := COALESCE(mutation.arguments->'content', '{}'::jsonb);
    resolved_version    := COALESCE((mutation.arguments->>'version')::int, 1);
    resolved_meta       := COALESCE(mutation.arguments->'meta', '{}'::jsonb);
    resolved_created_at := COALESCE((mutation.arguments->>'created_at')::timestamp, mutation.emitted_at);
    search_value        := NULLIF(current_setting('harness.mutation_search', true), '');
    links_value         := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val    := COALESCE(NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    INSERT INTO projections (domain, doc_type, id, content, version, links, meta, state, search, display_name, deleted_at, updated_at, created_at)
    VALUES (
        mutation.domain,
        mutation.doc_type,
        mutation.doc_id,
        resolved_content,
        resolved_version,
        links_value,
        resolved_meta,
        mutation.id,
        search_value,
        display_name_val,
        NULL,
        mutation.emitted_at,
        resolved_created_at
    )
    ON CONFLICT (domain, doc_type, id) DO UPDATE SET
        content      = resolved_content,
        version      = GREATEST(projections.version, resolved_version),
        links        = links_value,
        meta         = resolved_meta,
        state        = mutation.id,
        search       = search_value,
        display_name = display_name_val,
        deleted_at   = NULL,
        updated_at   = mutation.emitted_at;
END;
$$;

DROP INDEX IF EXISTS idx_projections_doctype_last_updated_by;
DROP INDEX IF EXISTS idx_projections_doctype_created_by;

ALTER TABLE projections DROP COLUMN IF EXISTS last_updated_by;
ALTER TABLE projections DROP COLUMN IF EXISTS created_by;
