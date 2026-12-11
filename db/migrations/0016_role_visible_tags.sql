-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Per-doctype field visibility for roles.
--
-- A role's `visible_tags` changes from a flat array to a map keyed by
-- doctype path (`*.*`, `domain.*`, `domain.Doctype`, `domain.Doctype.Child`).
-- The effective tag set for a doctype is the union of every entry whose key
-- matches it (prefix-match, like a permission `on`). The legacy array form
-- is normalised to the wildcard entry `{"*.*": [...]}` — the same shape the
-- reader falls back to when the field is absent.
--
-- The rewrite touches `projections.content` directly. The `iam.Roles`
-- derived columns (`search`, `links`, `display_name`) do not read
-- `visible_tags`, so they stay correct. The mutation log keeps the
-- pre-migration array shape; the reader accepts both, so a rollback replay
-- of a pre-migration mutation still loads.
--
-- Idempotent: only array-shaped values are rewritten, so a re-run (or a
-- database that already carries the map form) is a no-op.

-- UP
UPDATE projections
SET content = jsonb_set(content, '{visible_tags}', jsonb_build_object('*.*', content->'visible_tags'))
WHERE domain = 'iam' AND doc_type = 'Roles'
  AND jsonb_typeof(content->'visible_tags') = 'array';

-- DOWN
UPDATE projections
SET content = jsonb_set(content, '{visible_tags}', content->'visible_tags'->'*.*')
WHERE domain = 'iam' AND doc_type = 'Roles'
  AND jsonb_typeof(content->'visible_tags') = 'object'
  AND content->'visible_tags' ? '*.*';
