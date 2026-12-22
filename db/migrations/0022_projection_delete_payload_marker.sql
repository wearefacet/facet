-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Record the known-unpruned state on every new delete tombstone.
--
-- The RBAC scope guard treats a deleted row with `content = '{}'` as
-- pruned unless `meta.payload_pruned` is explicitly `false`. New tombstones
-- can legitimately have empty content (`{}`), and without the marker the
-- guard fails closed for them before any payload prune runs. The delete
-- trigger now stamps `payload_pruned: false`; `Cron::TombstoneContentPrune`
-- sets it to `true` when it clears the payload. Legacy empty tombstones
-- without the marker stay fail-closed.

-- UP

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
        last_updated_by = mutation.actioner_id,
        meta            = COALESCE(meta, '{}'::jsonb) || '{"payload_pruned": false}'::jsonb
    WHERE domain = mutation.domain
      AND doc_type = mutation.doc_type
      AND id = mutation.doc_id;
END;
$$;

-- DOWN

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
