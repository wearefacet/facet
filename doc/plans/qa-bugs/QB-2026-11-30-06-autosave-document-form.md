# QB-2026-11-30-06-autosave-document-form.md

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H0F7QJFRSQ489NRKXCX5EERM`      |
| Title      | Enregistrement automatique des modifications (à confirmer) |
| Status     | fixed — Option A (manual save, unsaved state made loud)     |
| Filed      | 2026-11-23                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Fixed      | 2026-11-30 — Option A                                     |
| Area       | frontend — `DocumentForm`                                 |
| Severity   | 🟡 usability (unsaved edits are lost)                     |
| Reporter   | QA (author unsure — "à confirmer")                        |

## Problem

The reporter says there is no autosave: after an edit, the user must click
**Save** for the change to take effect. The reporter is not sure — the lost
edits may come from a one-off bug rather than from a missing autosave.

## Verified behaviour in the code

`frontend/src/lib/components/features/document-view/DocumentForm.svelte` is a
**manual-save form**. It has a `handleSave` function (line 376), a Save button
(`m.common_save()`, line 323), and a `Ctrl/Cmd+S` shortcut bound to
`handleSave` (lines 507-522). There is **no autosave path**:

- No `$effect` or debounce writes the values bag to the server.
- A `grep` for `autosave` / `debounce` / `dirty` in `DocumentForm.svelte`
  returns nothing.

So the report is **correct as a description of the design**: the form saves on
the Save button, not on change. This is not a bug in the strict sense. It is a
product decision, and the user expected the opposite.

The lost edits the reporter also mentions are separate. The app arms a
`beforeunload` guard when the form is dirty (`frontend/src/lib/unsavedEdits.ts`,
used by the form). That guard catches a tab close or a refresh, but not every
in-app navigation. The reporter's exact loss is not reproducible from source.

## Way to fix

Two options. Pick one with the maintainer — this is a product decision, not a
patch.

**Option A — keep manual save, make the unsaved state loud (recommended for
v1).**

- Show a clear "unsaved changes" marker on the form header and on the sidebar
  row while the form is dirty.
- Block in-app navigation through the `unsavedEdits` gate, not only
  `beforeunload`. Today `hasUnsavedEdits()` exists; wire it into the router's
  navigation guard so a tab or page switch asks to save or discard.
- The doc (`doc/frontend/workflow.md` → document surfaces) must state that
  forms save on the Save button.

**Option B — add autosave.**

- Debounce a `Document::Update` after each field commit (the grid already does
  per-cell writes; the form does not).
- Show a "saving / saved" chip in the header.
- Keep the Save button for an explicit flush and a keyboard user.
- Risk: a required-field form (create mode) cannot autosave a partial row.
  Autosave must apply to **edit mode only**; create mode keeps the Save button.

Either option needs a story play function: edit a field, and assert the chosen
behaviour (Option A: the unsaved marker appears and navigation is blocked;
Option B: a write fires after the debounce).

**Files:** `frontend/src/lib/components/features/document-view/DocumentForm.svelte`,
`frontend/src/lib/unsavedEdits.ts` (navigation guard), and the form stories.

## Resolution (Option A)

Manual save stays; the unsaved state is now loud:

- The form header shows an **Unsaved changes** marker and a hint line while the
  form is dirty (create and edit).
- A guarded Back/Cancel and an `onNavigate` route guard ask before any in-app
  departure drops the edits; the shared `unsavedEdits` gate keeps the
  `beforeunload` guard for a tab close or reload.
- `doc/frontend/workflow.md` states the explicit-save contract.
- The `UnsavedChangesAreLoud` story asserts the marker and the hint appear after
  an edit.
