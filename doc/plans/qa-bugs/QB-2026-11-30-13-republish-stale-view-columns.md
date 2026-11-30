# QB-2026-11-30-13-republish-stale-view-columns.md

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H1EDM21GXSES5JKN7SRD3R8C`      |
| Title      | bug modification domaine publié                           |
| Status     | fixed (2026-11-30)                                        |
| Filed      | 2026-11-26                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | backend — publish overwrite, `core.CollectionView`        |
| Severity   | 🟠 functional (a republished domain keeps dead columns and refuses new ones) |
| Reporter   | QA                                                        |

## Problem

The user published a CRM domain with one field, `telephone`. The user copied
the domain to a draft, replaced the field with `mobile phone` and
`company phone`, and published over the old domain. The result:

- The list view of the republished domain **still shows the `telephone`
  column**, although the field no longer exists.
- The new columns `mobile phone` / `company phone` **do not appear**.
- Adding them by hand with the view editor shows them but **generates an
  error**.

## Verified behaviour in the code

The reported behaviour is the expected result of the publish code. This is a
real gap.

1. **Publish overwrite never touches `core.CollectionView`.**
   `publish_overwrite` (`src/domain/publish.cr:500-528`) upserts each doctype
   definition, then calls `reconcile_document_views` — which converges only
   `core.DocumentView` rows. The comments state it three times:
   `"CollectionViews are never touched"` (`publish.cr:43`, `:502`, `:534`).
   `ViewReconciler` says the same: `"CollectionViews are out of scope — they are
   live-authored"` (`src/domain/view_reconciler.cr:29`).

2. **The list surface reads the `CollectionView` config.** The table surface's
   columns come from the active view's `config.columns`
   (`ListView.svelte:362-375`). The old `telephone` view is a live
   `CollectionView` row. Publish left it untouched, so its `config.columns`
   still names `telephone`, and the new fields are absent.

3. **Rendering a dead column is silent.** `ListView` maps `config.columns`
   straight to table columns and resolves the label with a fallback
   (`resolveColumnLabel`). It does not drop a key that is no longer a field. So
   the dead `telephone` column renders.

4. **Adding a new column hits the gate.** The `CollectionViewGate` validates
   every `config.columns[].key` against the parent doctype and answers `422
   unknown_field` for a key that is not a field
   (`src/document/collection_view_gate.cr:208-213`). After the republish the
   live doctype has no `telephone`, but the stored config still lists it — so a
   save of the view (which re-validates the whole config) is refused. The
   reported error matches this `422`.

`/check` reports the same rule as a warning (`src/doctype/check.cr:787`), but
that is not where the user looks.

So the issue is confirmed, and it has **two independent causes**:

- **A. Publish does not reconcile live `CollectionView` rows** with the new
  doctype shape.
- **B. The renderer shows a column whose key is no longer a field**, and the
  write gate then refuses the whole config — the user is trapped.

## Way to fix

Fix both causes. A alone leaves the trap for any view the user authored by
hand; B alone leaves the stale columns.

**A — reconcile CollectionViews on publish overwrite.** Extend
`publish_overwrite` to prune dead column keys from each live `CollectionView`
of the republished doctype:

- After the doctype definition upsert, load the live `CollectionView` rows
  (general, `owner_id` absent — the same filter `scratch.cr:162-175` uses) for
  `{target_name}.{doctype}`.
- Drop every `config.columns[].key` that is not a field of the new definition.
  Keep the view's other config. Do this as a system update so no user grant is
  needed.
- Do **not** invent columns: the new fields show through the fallback only when
  `config.columns` is empty (`ListView.svelte:365-375`). If a pruned config
  becomes empty, clear `config.columns` so the fallback lists the new fields.

The reconciler's "CollectionViews are live-authored" note must be revisited:
the live shape follows the published doctype, so a republish must keep the
views consistent with it.

**B — make the renderer and the gate agree.**

- **Render:** drop a `config.columns` entry whose key is not a field of the
  current doctype, in `ListView`'s `columns` derivation, so a dead column never
  shows.
- **Gate:** when a stored config names a key that no longer exists, treat it as
  stale rather than a hard `422` that blocks the user. Either prune on read
  (server-side, in the gate's caller) or let the save drop the unknown key with
  a warning instead of a refusal. Decide with the maintainer; the current
  `422` traps the user in a view they cannot save.

**Files:** `src/domain/publish.cr` (reconcile CollectionViews),
`src/document/collection_view_gate.cr` (stale-key policy),
`frontend/src/lib/components/primitives/data/ListView.svelte` (drop dead
columns), `spec/domain/publish_spec.cr` (republish drops dead columns),
`doc/backend/domain-grants.md` / publish docs.

## Spec to add

A spec that publishes a domain with `telephone`, republishes it with `mobile` /
`company`, and asserts the live `CollectionView` config no longer names
`telephone` and a save of the view succeeds. This pins the exact reported
scenario.
