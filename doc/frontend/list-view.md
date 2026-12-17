# Listing surface (ListView)

The listing surface shows the documents of one doctype as a table. It is the
page at `/{domain}/{doctype}`. `ListView` owns the saved-view tab strip and
picks the surface (table, calendar, kanban, grid). `Table` owns the rows, the
manual sort, the manual filters, and the pagination. The filter bar itself is
a separate component — see [`filter-bar.md`](filter-bar.md).

## Source files

| File                                                          | Role                                                                                                       |
| ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `frontend/src/routes/[domain=notApi]/[doctype]/+page.svelte`  | The page. Parses the `filters[...]` URL params, renders the head, hosts `ListView`.                        |
| `frontend/src/lib/components/primitives/data/ListView.svelte` | The listing host. Fetches the `core.CollectionView` children, renders the tabs, dispatches to the surface. |
| `frontend/src/lib/table/Table.svelte`                         | The table surface. Rows, sort, filters, pagination, inline boolean edit, header drag-reorder.              |
| `frontend/src/lib/table/TableToolbar.svelte`                  | Toolbar wrapper that renders the `FilterBar`.                                                              |
| `frontend/src/lib/table/types.ts`                             | `Column`, `SortState`, `ToolbarActionsArgs`, `TableProps`.                                                 |
| `frontend/src/lib/collectionView/viewState.ts`                | The persisted manual state (localStorage). Vitest-tested.                                                  |

## Views and tabs

`ListView` reads the `core.CollectionView` children of the parent
`core.DocType` through the 60-second TTL cache. Each child is one tab. With
no children, the strip is not rendered at all — the listing shows the
**starter screen** (`CollectionViewStarter.svelte`): one card per surface
(table, kanban, calendar, grid), each opening the view editor with that surface
preselected. A view created from the starter defaults to **personal**
(`owner_id` = the viewer). Without the `create` permission the starter
shows an explanatory note instead of the cards. Trash mode with zero views
also lands on the starter — create a view first, then browse tombstones
through it. The active tab rides the `?view=` URL param, so a view is
deep-linkable. Admin surfaces pass `showTabs={false}` — no tabs, no
saved-view affordances, always the fallback columns (never the starter).

The tab strip carries the saved-view affordances: pin (the
`pinnedCollectionViews` account setting), edit or save-as, delete, and
create. See [`settings.md`](settings.md) for the pin store.

## Column reorder

Two doors set the column order of a saved view:

- **View editor.** The edit dialog's column list moves a column with the
  arrow buttons (see `CollectionViewColumnsForm`).
- **Table header.** On a saved view, a header drags onto another header and
  the drop applies the move. The affordance is pointer-only (HTML5 drag);
  the arrow buttons stay the keyboard path. Trash mode never reorders —
  tombstones cannot be updated.

The header drag is a `Table` capability (`columnsReorderable` +
`onColumnMove`); `ListView` owns the write: it applies the index move to the
active view's `config.columns`, PATCHes the `core.CollectionView` child, and
refreshes through the same cache-invalidate + refetch path the editor's save
uses. The affordance renders only when the viewer holds `update` on
`core.CollectionView` — a UI hint; the backend re-checks the write.

## The parent column

An owned-child doctype (one declaring `member_of`) carries its parent link
in the system-managed `meta.parent_id` — the schema deliberately defines
no back-reference field. The listing surfaces close that gap:

- **Default column.** The fallback column set (`showTabs={false}` listings
  and views with no saved columns) appends a Parent column for a child
  doctype, and the view editor's column seed ends with it. The header
  reads the parent doctype's name (`member_of`, e.g. `Booking`) —
  `resolveColumnLabel` resolves the key even when a saved view stores no
  label.
- **Cell and click-through.** The row fold keeps `meta.parent_id` beside
  the system timestamps, and the cell renders the standard reference
  Capsule with the `member_of` doctype as its target — the label hydrates
  from the parent's `display_name` and a click opens the parent through
  the same `onReferenceClick` path any reference cell uses (the peek
  drawer on the listing page).
- **Read-only by construction.** The column never edits (the grid's
  writability gate reads the def's `read_only` flag), never sorts (the
  backend list sort has no `parent_id` key), and never offers an Edit
  checkbox in the editor. The view editor offers it under Read-only for
  child doctypes and keeps treating the key as known when the schema
  changes.
- **Backend gate.** The `CollectionViewGate` accepts the `parent_id`
  column key and the reserved `parent_id__eq` grid base filter on owned
  children only — a root doctype's view carrying the key answers `422`.

## System columns in the listing

Every projection row carries four system columns beside `id`: `created_at` /
`updated_at` (timestamps) and `created_by` / `last_updated_by` (actor ids — the
`mutations.actioner_id` of the creating and the last-writing mutation, `null`
for system; see the backend [`http-layer.md`](../backend/http-layer.md) →
System columns). The listing surfaces show them without a schema field:

- **Row fold.** `Table.loadData` (and the Grid's `flattenListItem` /
  `flattenDocument`) copies all four from the item `meta` onto the row, so a
  column keyed `created_by` renders like any other field.
- **Default columns.** The fallback column set (`showTabs={false}` listings
  and views with no saved columns) appends `Created By` and `Last Updated By`
  after the schema columns (and after the parent column on an owned child), so
  every collection view displays the actors without per-view configuration.
- **Cell.** A bare account id (email or ULID) renders as a read-only `iam.Account`
  reference (the `Table` / `Grid` field resolver swaps the def's type for
  `reference`); the Capsule hydrates the account label and keeps the raw id
  when no label resolves. A machine principal (`system`, `system:migration`,
  …) is not an account, so the cell renders the localized **System** label
  (`m.common_system`) instead — never a capsule. A `null` actor renders the
  blank cell.
- **Not sortable.** The actor columns never sort — the backend list sort has
  no `created_by` key — so `sortableFields` drops them from the sort pickers.

## Bulk actions

The listing surfaces offer a checkbox selection that drives one shared
bulk bar. `ListView` owns the selection (`selected: Set<string>`), passes
`selectable` / `selected` / `onSelect` / `onSelectAll` to both `Table` and
`Grid`, and renders one `selectedActions` snippet into each surface's
toolbar slot. The surfaces only forward the snippet; the bar's content and
the writes live in `ListView`.

- **What the bar offers.** Delete (when the caller holds `delete`) plus one
  button per `doctype.actions` entry the caller may run. An action joins the
  bar when every required argument has a renderer (`argControl`) and it
  carries no `states` gate — one argument bag is collected for every selected
  row, so a per-row value has no meaning. Clear is always present.
- **Hidden surfaces.** Trash mode (`includeDeleted`) never offers a selection
  — tombstones are already deleted and Restore keeps its own per-row button.
  The bootstrap domains (`isSystemDomain`: `core`, `iam`, `app`) hide the bar
  too: the backend refuses to drop them, so no destructive bulk write is
  offered there.
- **The writes are a frontend queue.** No batch endpoint exists. A bulk run
  calls `delete()` or `action()` once per selected row, sequentially — one
  document mutation per row, each its own transaction. Parallel calls on
  overlapping aggregates would risk backend deadlocks. A per-row failure (a
  scoped 403, a guard 422) is expected: the row stays selected and the toast
  reports `N done, M failed`.
- **The selection clears when the visible set changes identity** — the
  table's page, a sort or filter change, or a tab switch. A hidden selection
  must never ride into a destructive write. The `Grid` has no pager (it is a
  virtual infinite-scroll buffer), so only the table's `Pagination` clears on
  page change. The grid's cell-range selection (its sum/avg stats chip) is a
  separate, read-only concern and never feeds the bar.

The `selectedActions` snippet receives `SelectedActionsArgs<T>` — the
selected keys and the visible rows.

## Deep links

| URL param                 | Meaning                                                                                                 |
| ------------------------- | ------------------------------------------------------------------------------------------------------- |
| `?view=<slug>`            | Open the named saved view.                                                                              |
| `?filters[key__op]=value` | Seed the manual filter map. Applies only when `?view=` is absent — a saved-view link keeps its own tab. |
| `?deleted=true`           | Trash mode. The table lists tombstones and appends a Restore action column.                             |

## Table listing

The `Table` re-fetches when the datasource identity, page, page size, sort,
or filters change. A filter or sort change resets the page to 1. The toolbar
emits `field__op` keys; the free-text search rides the bare `search` key in
the same map. The footer shows the range and, when the count is a lower
bound, an open range. The rows-per-page selector offers 10, 25, 100, 250.

The footer's total is derived client-side: the wire's `meta.count` counts
the matching rows from the page's offset (capped at 1000, `more` marks the
cap), so the absolute total is the rows before the page plus that remainder
— page 2 of 41 at 25/page reads 16 and shows "26–41 of 41" with a working
pager. A refetch whose page landed past a shrunken result clamps the page
to the last page and re-fetches, and the pager renders whenever the user is
past page 1.

## Persisted manual state

The manual state of a listing survives navigation. The user sorts a column,
adds filter chips, types a search term, picks a rows-per-page value, or drags
a grid column's edge — the `Table` and the `Grid` write that state to
localStorage, and restore it when the user comes back. The grid's toolbar
filter map rides the same per-view record (`sort` stays `null` — the grid's
sort is session-only by design), next to its manual column widths.

- **Storage.** `viewState.ts` holds one record per listing view:
  `{ sort, filters, rowsPerPage?, colWidths? }`. Reads are tolerant — a
  corrupt or wrong-shaped blob reads as absent, and a malformed member
  degrades alone. Writes are no-ops on the server and when storage is
  unavailable. Writers merge through `updateViewState(key, patch)` — the
  table's sort/filters/rows-per-page, the grid's toolbar filters, and the
  grid's column widths share one record without erasing each other.
- **Key.** `viewStateStorageKey(parentDocId, viewId, mode)` builds
  `facet.viewState.<doctype>.<viewId>.<live|deleted>`. Each saved view and
  each trash mode carry their own record; tab-less listings (no saved
  views) use the literal `default` as the view segment. A deleted view
  leaves a stale record behind; the record is tiny and never read again.
- **Restore.** The `Table` seeds its state at mount and re-seeds when the key
  changes (a tab switch or a trash-mode toggle), and resets the page to 1.
- **Precedence.** A non-empty `filters` prop wins over the stored map — a
  shared `?filters[...]` link is explicit intent. A stored sort wins over the
  `sort` prop seed. After a toolbar edit, the user's map owns the state and
  the write-back continues.
- **Grid precedence.** The grid merges three sources at mount: the view's
  `config.grid.filters` (the base filter, always applied), then the stored
  toolbar map (the user's last state — an edit on a base key persists), then
  the URL filters on top. The write-back merges into the shared record (the
  grid's saved column widths survive a filter edit); the `ListView` hosts
  it, next to the session-only sort overrides it already owns.
- **Grid widths.** Every header cell carries a drag handle on its right
  edge (pointer-only; the resizer is `aria-hidden`). A drag wins over the
  configured px width, clamps to 80–500px, and saves on drag end — pruned
  to the view's current columns, under the same per-view record. The
  `Grid` takes the `persistKey` prop for this; `null` (the default) keeps
  the widths in memory only.
- **Scope.** Per browser only. The saved `core.CollectionView` config stays
  the shared definition; this is presentation state.
- **Opt-out.** `ListView` accepts `persistKey`: `undefined` mints the key,
  `null` disables persistence. Stories that drive sort or filter interactions
  pass `null`, so a repeated run starts clean. `Table` and `Grid` take the
  same prop — `null` by default, so no other consumer persists by accident.

## Quirks

- The table instance survives a table-to-table tab switch. The state swap
  happens through the key change, not a remount. A switch through kanban or
  calendar unmounts the table; the remount restores from storage.
- The localStorage record is written on every toolbar edit. The compacted
  map (what the datasource receives) is not stored — the raw map is, so
  seeded-empty chips keep their toolbar visibility on restore.
- `ToolbarActionsArgs` (the export affordance) reports the live sort and the
  compacted filters. A restored state flows into it unchanged.
