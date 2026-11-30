# QB-2026-11-30-09-table-row-selection.md

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H1E3PGGW3M8M3Z3J1DZE31R9`      |
| Title      | select (lists)                                            |
| Status     | verified (was already `verified` — no file existed)       |
| Filed      | 2026-11-26                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | frontend — list surface (`ListView` → `Grid` / `Table`)   |
| Severity   | 🟡 feature request / usability (delete needs opening each row) |
| Reporter   | QA                                                        |

## Problem

To delete a contact from the CRM contact list, the user must open the contact
detail first. The user wants a checkbox in the list to select contacts and
delete them in bulk.

## Verified behaviour in the code

The table components **already support selection**, but the document list does
not enable it.

- `frontend/src/lib/grid/Grid.svelte` has a `selectable` prop (line 93) with a
  checkbox gutter (lines 1998-2091), `checkedSet`, an all-selected state
  (lines 1920-1924), and a selection toolbar (line 2369:
  `{#if selectable && (selected?.size ?? 0) > 0}`).
- `frontend/src/lib/table/Table.svelte` has `selectable`, `selected`,
  `onSelect`, `onSelectAll` (lines 37-40, 76-83) and a Bits UI `Checkbox` in the
  header and rows (line 648).
- **The document list does not pass `selectable`.** `frontend/src/lib/components/primitives/data/ListView.svelte`
  renders `<Grid …>` (line 843) and `<Table …>` (line 866) with **no
  `selectable` prop and no selection handlers**. A `grep` for `selectable`
  across `frontend/src` shows no caller in `ListView`.

So the report is confirmed: the list surface has no checkboxes, and the user
must open each row to delete it. The capability exists one layer down and is not
wired.

## Way to fix

Wire selection into `ListView`, using the props `Grid` and `Table` already
expose.

1. Add `let selected = $state(new Set<string>())` and pass
   `selectable={true}` plus `{selected}` / `onSelect` / `onSelectAll` to both
   `Grid` and `Table`.
2. When the selection is non-empty, show a bulk action bar (the `Grid` already
   has a slot at line 2369; mirror it for `Table` through `toolbarActions`).
   Offer **Delete** first — the reported need.
3. Bulk delete runs `driver.domain(d).doctype(dt).delete(id)` per selected row
   behind one confirm dialog (reuse `ConfirmDialog`). Respect the caller's
   `delete` grant: hide the action when `!can(doctype, 'delete')`.
4. Clear the selection after the delete and after a view/page change.

Trash mode (`includeDeleted`) must not offer selection delete — tombstones are
already deleted; that surface has its own Restore action.

Add a story play function in `ListView.stories.svelte`: select two rows, click
Delete, confirm, and assert two `delete` calls fire and the selection clears.

**Files:** `frontend/src/lib/components/primitives/data/ListView.svelte`,
`frontend/src/lib/components/primitives/data/ListView.stories.svelte`.

## Scope note

The report names only Delete. If the product wants other bulk actions (export,
tag, assign), the same selection state serves them; add them one at a time.
