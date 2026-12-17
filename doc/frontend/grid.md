# Grid View

The grid surface shows a listing as a spreadsheet: one row per document, one column per
field, a selected cell, range selection, keyboard navigation, and per-cell editing. It is
one of the `core.CollectionView` listing surfaces (`surface === 'grid'`). Each cell renders
through the same `FieldValue` renderer the table uses, and every write follows the platform
rules — schema validation, RBAC, and the mutation log. The grid is not a spreadsheet engine:
there are no formulas, no free cells, and no rows outside the listing.

`ListView` mounts the surface for a view whose `surface` is `grid` (the surface picker
offers `grid`; the tab carries the grid glyph). The view's `config.columns` feed the grid
columns — writability re-derives from the doctype schema. `config.grid.filters` seed the
toolbar filter map under the persisted toolbar map and the page's URL filters, and
`config.grid.sort` seeds the session sort; a header click overrides the sort per view for
the session. A `{#key}` wrapper remounts the surface per view, so a mount-seeded filter
map never leaks across tabs. Trash mode never renders the grid — a tombstone cannot edit —
and falls back to the table.

## Source files

- `frontend/src/lib/grid/Grid.svelte` — surface shell: the row buffer with its merge-by-id
  data layer, continuous scroll and window virtualization, toolbar, sticky frozen columns,
  gutter + checkbox, cell rendering, range selection, keyboard navigation, TSV copy,
  footer, live WebSocket patches, and the per-cell editors.
- `frontend/src/lib/grid/types.ts` — `GridColumn`, `GridProps`.
- `frontend/src/lib/grid/selection.svelte.ts` — active cell and range anchor, addressed by
  row id (pure logic; the grid maps ids to visual indices).
- `frontend/src/lib/grid/clipboard.ts` — TSV serialize + parse, and the copy text (pure
  logic).
- `frontend/src/lib/grid/filterMatch.ts` — the client-side `field__op` matcher behind the
  created row's "hidden by filter" dim (pure logic).
- `frontend/src/lib/grid/floatPlacement.ts` — the portalled panels' one-shot viewport
  placement (`portalFloater`).
- `frontend/src/lib/grid/writeQueue.ts` — per-row write batching, concurrency cap, and the
  action-scoped session undo/redo history.
- `frontend/src/lib/grid/coerce.ts` — raw text → typed value for the text editors and the
  paste path.
- `frontend/src/lib/grid/editors/` — the per-type cell editors over the existing form
  inputs (`CellEditor` shell + one editor per type).
- `frontend/src/lib/grid/fieldTypes.ts` — the field-type capability sets both the surface
  and the editor read (see below).
- `frontend/src/lib/grid/newRow.ts` — the draft new-row line's draft model: the create
  body, the defaults preview, the required gate over `newRowFields` (the schema with the
  composition parent appended as required), and the clean/dirty split (pure logic).
- `frontend/src/lib/grid/Grid.stories.svelte` — Storybook stories (component tests).
- `frontend/src/lib/components/primitives/data/CollectionViewGridForm.svelte` — the view
  editor's grid form.
- `frontend/src/lib/components/primitives/data/CollectionViewGridForm.stories.svelte` —
  Storybook stories for the form.
- `frontend/src/lib/collectionView/config.ts` — the grid branch of `buildConfig` /
  `validateDraft` (the pure config logic the editor runs before save).
- `frontend/src/lib/collectionView/types.ts` — `GridViewConfig`.

## Config

```yaml
surface: grid
config:
  columns:
    - { key: title, width: "300px" }
    - { key: value, width: "160px" }
    - { key: won, width: "96px", editable: false }
  grid:
    frozen: 1 # leading columns pinned left (after # and checkbox)
    filters: { status__ne: lost } # view-level base filter, as on kanban
    sort: ["-value"] # ListParams.sort format; default ["-updated_at"]
    allow_create: true # sticky new-row bar; absent = off
```

The grid reuses the table's `config.columns` array, so a view's columns survive a surface
change. Grid-only settings live under `config.grid`, the same nesting `calendar` and
`kanban` use.

### Column semantics

| Key        | Table                                       | Grid                                                                                                                                                                      |
| ---------- | ------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `editable` | `true` only on booleans; absent = read-only | A writable column is editable unless `false`. Only the opt-out persists — the editor drops a checked flag, so a stored config never carries a redundant `editable: true`. |

A writable column is a schema field whose type is in `WRITABLE_FIELD_TYPES`
(`grid/fieldTypes.ts`) and that is none of `read_only`, `write_only`, or
replicated — a replicated field is a server-copied value, and a caller write
answers 422 (see `Document::Validation`'s read-only gate). The system
timestamps (`created_at` / `updated_at`) and actor columns (`created_by` /
`last_updated_by` — a read-only `iam.Account` reference for a bare account id (email or ULID), the localized System label for a machine principal) render but never edit. Containers, `data`, `file`,
`secret`, and `any` never edit — the peek drawer owns them.

### Field-type capabilities (`grid/fieldTypes.ts`)

`WRITABLE_FIELD_TYPES` is the set the cell editors cover; `isWritableField` adds the schema
flags. `Grid.svelte` and the view editor both import these — the two surfaces cannot drift
apart on what a cell can write.

The system `parent_id` column of an owned-child doctype (`member_of` set) rides the same
mechanism as the timestamps: the row fold keeps `meta.parent_id`, `fieldFor` resolves a
read-only reference def against the parent doctype, and the cell renders the standard
clickable Capsule (label from the parent's `display_name`, click opens the parent). It never
edits on an existing row and never sorts — the header renders plain. The grid appends the
column itself when the view config omits it (a child's listing always shows its owner), and
the ghost row edits it — the required parent picker the create needs (below). See
[`list-view.md`](list-view.md) → The parent column for the full contract.

## Surface

`ListView` hands the surface its datasource, the doctype driver, the resolved columns, the
merged filter map, the active sort, and the toolbar actions; a row click opens the peek
drawer, a reference click opens the referenced document. `Grid.svelte` mounts the table's
toolbar pattern (search, filter chips). On top of that it adds:

- **The row buffer and the order rule (R1–R4)** — the grid keeps an ordered, id-keyed
  buffer of rows. The server order applies only when the buffer is (re)built: on mount,
  on a sort or filter change, on a manual refresh. Every later arrival merges by id: a
  known id updates in place (the row keeps its position), an id arriving again in a later
  block is skipped, a server-deleted id is removed. Creating or editing a row never
  reorders or removes rows on screen — editing the sort key or `updated_at` only patches
  that row's values.
- **Continuous scroll** — the grid does not page. The buffer loads in blocks of the
  `pageSize` prop, fetched by page offset behind an `IntersectionObserver` sentinel with a
  480px lead; a block that comes back short (or whose uncapped offset-relative count the
  block already consumed) ends the scroll. Rendering is windowed: only the visible slice
  plus an 8-row overscan renders, with spacer divs keeping the scroll height, so thousands
  of rows stay cheap. `data-row` carries the absolute buffer index, and keyboard moves
  scroll the target row into view. "Back to top" floats near the bottom edge and docks at
  the end; ⌘Home / Ctrl+Home jump to the top. The footer shows the row count from the first
  block ("1,234 rows"; the capped count renders "1,000+ rows"). Accepted limitation:
  offset paging while rows move on the server (e.g. under a `-updated_at` sort) can skip a
  row at a block boundary — a rebuild fixes it; keyset pagination is a possible later
  improvement.
- **Live rows** — the grid subscribes the doctype's collection WebSocket (`live` prop,
  on by default): a loaded row's remote update is refetched and patched in place,
  a remote delete removes the row, and rows created elsewhere raise a
  "N new rows · Refresh" chip instead of inserting — the same non-inserting rule the
  merge keeps for foreign creates. Delivery is at-most-once with no replay, so a socket
  reconnect also raises the chip. The chip's refresh is an explicit rebuild (buffer
  cleared, scroll to top). The grid deliberately does not rebuild when the host re-wraps
  the datasource (the pager surfaces' refreshSignal seam): the buffer owns its order.
- **Frozen columns** — the first `grid.frozen` data columns stick left over px widths
  (`position: sticky`); the rightmost sticky cell carries the frozen-edge shadow. A non-px
  width renders at the default width and never freezes. The header row sticks to the
  scroll box's top edge.
- **Column resize** — every header cell carries a drag handle on its right edge
  (pointer-only; the resizer is `aria-hidden`). A drag overrides the configured px width
  live — the column template and the frozen offsets follow — and clamps to 80–500px.
  Drag end saves the widths (keyed by column key, pruned to the view's current columns)
  under the same per-view localStorage record the toolbar filters ride, through the
  `persistKey` prop (`null` — the default — keeps them in memory; see
  `doc/frontend/list-view.md` → Persisted manual state). The header label carries a
  `title` tooltip, so a narrowed column still reveals its full name on hover.
- **Selection model** — `selection.svelte.ts` owns the active cell and the range anchor,
  addressed by row id (the `null` id names the draft new-row line) so a selection follows
  its row through inserts and scrolls. The grid maps ids to visual indices for rendering
  and keyboard moves. Arrows, Tab, Home, and End move; Shift extends; the gutter click
  selects a row; drag extends a range. Esc clears. Enter and Space open the peek drawer,
  except on a writable cell where editing takes over; Mod+Enter opens the peek drawer from
  any cell — the keyboard's reliable path to the row's document. Hovering a row's gutter
  swaps the
  line number for an open button that opens the peek drawer through the same handler —
  the row's mouse path to the document (the gutter around the button keeps the
  selection behaviour, and a write in flight keeps the spinner).
- **Copy & paste** — ⌘C serializes the range as TSV in the raw stored form (money copies
  `120000`, enums copy the key, a range cell copies its two stored bounds as
  `start → end` — a `period`'s UTC instants, a `dateperiod`'s calendar dates). A native
  paste on the focused cell reads the same grammar back — Excel's copy dialect included
  (`\r\n` row breaks, quoted multi-line cells, `TRUE`/`FALSE`, thousands-separated
  decimals like `1,234.56` / `1 234,56`, currency-formatted amounts like `$ 85,000.00` /
  `1 200,00 €` — the token strips and the cell keeps its own currency). The block lands
  with its top-left at the
  selection's top-left and never leaves the loaded page: rows and columns past it are
  skipped, as are read-only cells (one toast counts them). A cell whose text does not
  coerce keeps its value and takes the error frame (Esc drops it; the frames reset on
  every paste — they always reflect the latest attempt — and a paste mark fades out on
  its own, a 5 s hold then a 3 s ease; write errors keep the Esc-revert contract and do
  not fade); each touched row sends one PATCH. One paste is one undo unit — a single
  ⌘Z reverts the whole block, ⌘⇧Z re-applies it. After the paste the selection covers
  the pasted block.
- **Ghost create row and draft** — the grid renders a permanent ghost row at the
  top of the buffer (`grid.allow_create`, AND-ed with the viewer's `create` grant):
  empty cells, the `+` gutter, and the declared defaults held back until the draft
  stages. The row is dormant until the user clicks it (any cell or the gutter) or
  enters it with the keyboard — ↑ from the first row, Home, ⌘Home. Staging shows the
  italic "New {doctype} — type to create" prompt on the first writable column and
  previews the declared defaults faintly in their cells. Typing opens the per-type
  editor from the create grant (not `update` — a create-only role still uses the row;
  booleans are inert until the row exists). A commit stages into the draft, and the
  create fires as soon as the draft satisfies the required-no-default fields the
  columns expose (the client gate — the server re-checks everything on the POST, and
  its defaults fill the rest). On a child doctype (`member_of` set) the gate reads
  `newRowFields` — the schema with the composition parent as a required reference — so
  the draft holds until the parent cell is named, and the create routes through the
  parent's nested route (`children(rel).create`), never the flat POST the backend
  refuses with 422. A definition whose `children` entry no longer declares the relation
  answers the create form's broken-link 422 before any server call. A blocked commit stays silent after one heads-up
  toast: the missing cells carry an italic "{field} required" hint, the design's
  "created once named". While the draft is unsaved — staged but blocked, a create in
  flight, or held by a refusal — the whole line takes the faint danger tint and the
  missing-required hint shows in the danger colour; the `+` gutter carries the
  spinner while the create flies and turns danger on a refusal. The tint drops when
  the create lands or Esc clears the draft (a clean draft row closes; Esc clears
  again to drop the draft back to its dormant state). A refused create (422) keeps
  the draft under error frames with the failure label naming the reason (the cells
  the 422 `details` name take the frame and speak through the validation catalogue).
  A 403 reverts the draft, toasts, and locks the row off for the session — the
  row-403 contract. On success the created row lands at the top of the buffer, under
  the ghost row — no refetch, so the server's sort cannot move it away. It is
  selected by id, highlighted for a moment, and its first editable cell takes the
  focus. Values typed while the create flew ride a follow-up PATCH onto the created
  row. A created row the active filter excludes stays visible but dimmed, with the
  reason in the gutter's tooltip, until the next rebuild re-asks the server
  (`filterMatch.ts` evaluates the scalar `field__op` grammar client-side; an
  operator it cannot evaluate never dims). Creates are not undo units — ⌘Z after a
  create walks the last PATCH group.
- **Cell editing** — Enter, F2, double-click, or a typed character opens the
  `CellEditor` for the field type (the editors wrap the existing form inputs: `MoneyInput`,
  `DatetimePicker`, `ReferencePicker`, and so on). Booleans flip in place with no edit
  mode. Writes go through `writeQueue.ts` — one PATCH per row, concurrency cap 4, with a
  stacked session history (⌘Z undo, ⌘⇧Z / ⌘Y redo). One user gesture is one undo unit:
  a cell commit, a boolean flip, or a whole pasted block — and an undo write never
  records itself, so ⌘Z walks the stack instead of toggling the last state. Integer-family
  values the lossless parse holds as exact strings (an int64 past 2^53) ride every PATCH as
  raw JSON numbers (`encodeLosslessIntFields` keyed to the doctype's `integer`/`duration`
  fields — see [`workflow.md`](workflow.md) → Lossless integer round-trip), so an undo or
  redo of such a cell is accepted, never a quoted-string 422. The gutter
  cell is the row's commit status: the line number yields to a spinner while the row has
  a write in flight (a pasted block spins every touched row), and it takes the danger
  tint with the first failure's tooltip when a write fails — the number stays, so the
  row keeps its anchor. A success returns the plain number; no extra flash. A rejected
  cell keeps the typed text under a local error state, and a floating failure label
  under the cell names the reason: the cells the 422 details name speak through the
  validation catalogue (a format refusal, a duplicate, a range), the other written
  cells carry the generic failure text. The label shows only while the pointer sits on
  the failing cell, and hides the moment the pointer leaves. Esc reverts the cell, and
  the label goes with the error; a 403 reverts, raises a toast, and locks the row read-only for the
  session. An open editor commits and closes when the grid scrolls or the window resizes
  (its portalled panels are placed in viewport coordinates; a detached panel would lie
  about its anchor). A refetch re-applies in-flight cell values and leaves the open editor
  open. The `longtext`, `datetime`, and period editors float over the cell — five datetime
  segments (or two bound pickers) never fit one column — and the datetime and period
  frames show the parsed value while typing: the stored UTC form (a `period`'s
  `start → end`) the complete entry will commit; a partial edit holds the last complete
  value. A `date` cell edits in the cell box — a calendar date never converts, so the
  segments are the value.

## Editor

`CollectionViewGridForm` (embedded in the `CollectionViewEditor`) authors the config:

- **Grid settings** — a frozen-columns select (0 to the column count, `None` at 0) and a
  new-rows `Toggle` that persists `allow_create`; absent keeps the grid read-only at the
  create door. Removing a column clamps the frozen count to the remaining set.
- **Column builder** — the two-pane picker with the grid sections. The available pane
  groups the remaining fields into **Editable in grid** (writable schema fields) and
  **Read-only** (`data`, `read_only`, and replicated fields, the system timestamps); `write_only` fields
  are never offered. Each selected row carries the label input, the field key, the type
  badge, the Edit checkbox (writable fields only), the Frozen marker (rows inside the
  frozen count), and the remove action. A computed column shows the fx note, a
  replicated one the replicated note; a key that no longer resolves to a field shows a
  warning note — the row stays until the author removes it.
- **Row sort** — a field `Select` over the sortable fields plus the system timestamps, and
  an ascending/descending toggle that composes the one-entry `sort` array with the `-`
  prefix (the kanban rule). Omitted when unset — the surface defaults to `['-updated_at']`.
- **View-level base filter** — an embedded `FilterBar`.

The draft values live in the parent (`CollectionViewEditor`); each bindable prop
round-trips the writes, and the column mutations replace the array — the same pattern the
kanban form uses.

`buildConfig`'s grid branch normalizes the saved config: it drops `editable` from
non-writable columns (a stale flag the gate would reject), keeps only the `editable: false`
opt-out, drops a stale `summary` key (the Σ row is gone; older views may still carry one),
clamps `frozen` into `0..columns.length`, composes the sort only when the field still
resolves to a sortable def, and drops stale filter keys against the editor's filterable
set. `validateDraft` blocks save on the same at-least-one-column rule the table uses.

The form's stories assert the column semantics through the DOM; the stored-config rules
are pinned in `collectionView/config.spec.ts` (the `buildConfig — grid` block), and the
editor stories read the saved payload back from the driver (`CreateGrid`, `EditGridSave`).

## Gate status

The backend `Document::CollectionViewGate` validates all four surfaces — `table`,
`calendar`, `kanban`, and `grid` (see
[`backend/collection-view.md`](../backend/collection-view.md) → Config validation). The
grid rules: at least one column, known column keys, `summary` only on aggregate-able types
(a legacy rule — the surface no longer renders a Σ row, and the editor no longer authors
the flag; `buildConfig` drops a stale key on save), `editable: true` only on writable
fields, `grid.frozen` within the column count, `grid.filters` keys that serve their
operators, and `grid.sort` entries that exist and are sortable. The frontend
`buildConfig` normalization applies the authoring-time rules at save.

## Quirks

- The surface has a filter bar (the table rule) — the grid is a working surface, not a
  read-only projection.
- One row height (40 px); no density config. The grid renders no rows-per-page selector
  and no pager — the footer is the row count ("8 rows") plus the selection chip.
- The toolbar has no undo or fill buttons — undo and redo are keyboard-only (⌘Z, ⌘⇧Z / ⌘Y),
  and fill is the fill handle in a later phase.
- Undo and redo skip keys a row no longer carries (another actor or a later action
  changed them) with one error toast per press — `grid_undo_skipped` / `grid_redo_skipped`.
- An undo or redo press first waits (`writeQueue.settle()`) for every write queued before
  it, so the entries of a paste still in flight are all recorded when the pop runs — one
  press pops the complete action, never a resolved-only subset. A revert or re-apply the
  backend refuses is loud: one error toast counts the failed rows (`grid_undo_failed` /
  `grid_redo_failed`) while the per-cell error frames keep the reason, and the group sits
  on the redo stack, so ⌘⇧Z re-attempts it.
- Fill down is a later phase. The always-present ghost create row and its draft ship
  (`allow_create` + the viewer's `create` grant); paste-overflow into the draft row — the
  design's paste preview — is the next phase of it.
- Paste reads the ISO grammar and the copy forms — the stored raw values, `→` ranges,
  and locale-shaped decimals. Excel's localized date text (`30/09/2026`) needs a reformat
  before it lands.
- The enum chip carries the value colour in the tinted background and dot, and the label in
  the theme ink — the design mock's value-coloured text fails AA contrast on the light
  theme.
- The grid owns the focus indicator: a pointer press focuses the pressed cell (never an
  inner control), a keyboard move carries the DOM focus to the new focus cell, and the
  cells paint no user-agent outline — the focused cell's ring is the one highlight. The
  UA outline would only paint while the window is focused, so it read as a stray
  highlight that vanished on screenshots.
- The grid's floaters all portal to the document body through the `portalFloater` action
  (`grid/floatPlacement.ts`) — no panel clips against the grid's scroll box: the enum
  listbox, the reference picker's record menu (via its `portalMenus` prop), the money
  input's currency menu, the cell's failure label, and the floating editor frames (the
  `longtext` and the datetime-family editors). A one-row grid has no room to flip inside
  the scroll box — the room above the first cell holds only the header — so the frames
  left the box with the pickers. The placement is viewport-aware and one shot — editors
  close on grid scroll and window resize, so nothing repositions while a panel is open.
  A drop panel (a menu, a list, the failure label) sits below the anchor when it fits
  under it, above when it fits over it, otherwise on the roomier side with the height
  capped to the space; shifted into the viewport. The record menu spans its anchor's
  width (the field's in-flow width); the enum list and the failure label keep their
  natural width. A cover panel (an editor frame) sits on the anchor cell's top-left — it
  replaces the cell — and flips to growing upward from the cell's bottom when the
  viewport has no room below; the `longtext` frame takes the cell's width, the datetime
  and period frames keep their max-content width. The editor frame's placement is
  synchronous (`immediate`) — the child editor mounts and takes the focus in the same
  flush, and a focused input poking past the scroller's bottom on a last-row cell would
  trip the close-on-scroll contract before a deferred placement landed; the placement
  re-measures one frame out. The move keeps the focus and the text selection a freshly
  mounted editor set — reparenting blurs the active element, and the seeded draft would
  lose the keystrokes that follow — and the restore runs after the panel renders again
  (focus refuses a `visibility: hidden` element). Every cell editor focuses with
  `preventScroll`: the grid owns the scrolling (`ensureRowVisible`, `ensureCellVisible`),
  and a focus reveal into the scroll box reads as a user scroll — the open editor would
  commit and close on its own open.
- The picker panels carry global DOM ids (`grid-enum-opt-*`, the picker's listbox ids);
  only one editor opens at a time, so the ids never collide.
- The stories seed explicit column sets, not `defaultColumns` — the fixture loader sorts
  the schema fields alphabetically, so the seeded set shifts with the fixture.
