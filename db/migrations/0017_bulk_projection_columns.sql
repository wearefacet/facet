-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Per-row projection values on `mutations` for the set-based bulk ingest.
--
-- The projection trigger reads `display_name`, `search`, and `links` from
-- transaction-local GUCs (`harness.mutation_display_name` / `..._search` /
-- `..._links`). A GUC cannot vary per row, so a multi-row
-- `INSERT INTO mutations SELECT …` cannot stage them — that coupling is
-- what pins the bulk document import to one statement per row (see
-- `doc/backend/portable-domains.md` → Set-based ingest).
--
-- Three nullable columns carry the values per row instead:
-- `projection_display_name`, `projection_search`, `projection_links`. The
-- create trigger prefers a non-null column value and falls back to the
-- GUC when the column is NULL — every existing writer (HTTP writes, the
-- per-row import path, compaction snapshots, rollbacks) keeps staging
-- GUCs and stores NULL in the new columns, so its behavior is unchanged.
-- The bulk import is the only writer that fills them.
--
-- Empty-string handling: the set-based writer wraps its values in
-- `NULLIF(..., '')`, so a computed-empty value reaches the column as NULL.
-- The trigger reads the column as-is and falls back to the GUC only when
-- the column is NULL — both paths store NULL for a computed-empty label.
--
-- The column choice over a jsonb sidecar key: three typed columns keep
-- the trigger's reads direct (no jsonb extraction on the hot path), make
-- the NULL sentinel explicit, and let `display_name` reuse the projections
-- column width (255) for the same truncation guarantee.
--
-- The rewrite preserves the actor stamping migration 0012 added: both
-- `created_by` and `last_updated_by` take the creating mutation's
-- `actioner_id`, and the resurrection branch resets them like the other
-- lifecycle columns.

-- UP
ALTER TABLE mutations
    ADD COLUMN projection_search        text,
    ADD COLUMN projection_links         jsonb,
    ADD COLUMN projection_display_name  varchar(255);

CREATE OR REPLACE FUNCTION projection_from_create(mutation mutations)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    search_value     text;
    links_value      jsonb;
    display_name_val text;
BEGIN
    search_value     := COALESCE(mutation.projection_search, NULLIF(current_setting('harness.mutation_search', true), ''));
    links_value      := COALESCE(mutation.projection_links, NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
    display_name_val := COALESCE(mutation.projection_display_name, NULLIF(current_setting('harness.mutation_display_name', true), ''), NULL);

    INSERT INTO projections (domain, doc_type, id, content, version, links, meta, state, search, display_name, deleted_at, updated_at, created_at, created_by, last_updated_by)
    VALUES (
        mutation.domain,
        mutation.doc_type,
        mutation.doc_id,
        COALESCE(mutation.arguments->'content', '{}'::jsonb),
        1,
        links_value,
        COALESCE(mutation.arguments->'meta', '{}'::jsonb),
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

-- DOWN
-- Restore the body 0012 left — the last definition before this migration
-- (0014 touches only a comment; 0013/0015/0016 do not redefine the
-- function): GUC-only projection values plus the actor stamping.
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

ALTER TABLE mutations
    DROP COLUMN IF EXISTS projection_search,
    DROP COLUMN IF EXISTS projection_links,
    DROP COLUMN IF EXISTS projection_display_name;
