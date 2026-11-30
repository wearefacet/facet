# QB-2026-11-30-09 — Bulk actions on the list surfaces (v1.1)

| Field      | Value                                                                   |
| ---------- | ----------------------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H1E3PGGW3M8M3Z3J1DZE31R9` (parent plan)       |
| Status     | **design — validated, no code yet**                                      |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)                            |
| Area       | frontend — `ListView` → `Grid` / `Table`; no backend change              |
| Predecessor | [`QB-2026-11-30-09-table-row-selection.md`](QB-2026-11-30-09-table-row-selection.md) (v1 = bulk delete) |

## Scope

v1 wired selection into `ListView` with **one** bulk action (Delete). v1.1
makes the selection bar **data-driven**: it offers Delete plus every
doctype action the caller may invoke, without hard-coding each action.

The selection plumbing is identical for both. Only the bar's content and
the per-row call differ.

## Decisions taken

| #   | Decision                                                                                                                  | Why                                                                                                                                     |
| --- | ------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- |
| D1  | **Frontend queue, sequential.** No batch endpoint.                                                                        | One mutation = one transaction is the store contract (`Document::Delete` wraps its insert with `ignore_if_set: true`). A batch would be a new architectural promise no other write surface has. |
| D2  | **Bulk delete and bulk named actions ship. Bulk update does not.**                                                        | An action carries one argument bag for all rows — that is a real bulk operation. A patch is an absolute value derived from one row; applying it to many needs a "field = literal" form, a separate feature. |
| D3  | **The bar is data-driven from `doctype.actions`, filtered by `can(qualified, act.key)`.**                                   | "Any action" for free; the RBAC gate matches the document show page's menu.                                                              |
| D4  | **A dedicated `selectedActions` snippet prop, not `toolbarActions`.**                                                       | `toolbarActions` is the host's toolbar (export/import) and carries `ToolbarActionsArgs`; conflating it with selection state would couple two concerns. |
| D5  | **An action with a required argument the prompt cannot render is hidden in bulk.**                                         | The args prompt would have to run per row; the bulk bar has one bag. `argControl(arg) === null` is the same test the show page uses.    |
| D6  | **Trash mode (`includeDeleted`) offers no selection.**                                                                     | Tombstones are already deleted; restore keeps its per-row `RestoreButton` surface.                                                       |
| D7  | **Selection clears when the visible row set changes identity** (table page, sort, filter, tab).                           | A hidden selection must never ride into a destructive write.                                                                             |
| D8  | **The Grid's cell-range selection and its checkbox selection are independent.** The bulk bar reads only `selected`.        | The Grid already owns a cell range (`selRange`) with its own stats chip. Mixing the two in one bar would make "delete" mean two things.   |

## Why not a batch endpoint (D1 in detail)

- **Atomicity is already free per document.** Two sequential `DELETE`s are
  two atomic transactions. A batch only makes *N* documents atomic *together*
  — stronger than the bug needs, and a promise the store makes nowhere else.
- **Event delivery is at-most-once by decision** (`XREADGROUP no_ack`, no
  `XACK`/`XPENDING`). A batch does not repair a dropped event; it only
  shrinks the window.
- **RBAC is per document.** `Document::Delete.authorize_delete` runs per row.
  A batch must decide all-or-nothing versus best-effort — a product
  decision with no clear answer. The queue reports partial success instead.
- **Long locks.** *N* hook runs, *N* cascades and *N* recomputes inside one
  outer transaction invite deadlocks with concurrent edits.
- **Contract cost.** A new route needs admission rules, an `Allow` header,
  an OpenAPI entry, an audit doc, and specs — large for a checkbox action.

If a genuinely atomic multi-document delete is ever required, it belongs in
the parent doctype's delete hook/cascade (already inside the parent's
transaction), not in a selection surface.

## Design

### Selection state (v1, unchanged)

`ListView` owns `selected: Set<string>`, passes `selectable`, `selected`,
`onSelect`, `onSelectAll` to **both** `Grid` (props L87-102) and `Table`
(props L37-40). Both surfaces already render the header/row checkboxes and
the selected-count footer — no change there.

### The bar

Both surfaces render the host's snippet in their own toolbar area — the same
seam `toolbarActions` uses:

- `Table` → inside `TableToolbar`'s `actions` snippet (L648-650).
- `Grid` → inside its `TableToolbar` `actions` snippet (L1968-1972).

New prop on **both** surfaces:

```ts
selectedActions?: import('svelte').Snippet<[SelectedActionsArgs<T>]>;
```

```ts
export interface SelectedActionsArgs<T> {
  selected: ReadonlySet<string>;
  rows: T[]; // the visible page's rows (for labels in the confirm copy)
}
```

`ListView` renders one snippet into both. The bar is **not** rendered by
`Grid`/`Table` themselves — they only forward the snippet, keeping the
surfaces symmetric and free of business logic.

### The bar's content

```
[N selected]  [Delete]  [<action label>…]  [Clear]
```

- **Delete** — shown when `can(qualified, 'delete')`. Hidden in trash mode.
- **Action** — one button per `doctype.actions` entry where:
  - `can(qualified, act.key)` holds, and
  - every **required** arg has a renderer (`argControl(arg) !== null`), and
  - `act.states` is **absent** — a state-gated action has no single valid
    state across a mixed selection, so bulk cannot promise it. (See risk R3.)
- **Clear** — always.

**System-domain gate.** When `isSystemDomain(doctype.domain)` holds (`core`,
`iam`, `app`), the bar shows **only** Clear — no Delete, no actions. The same
predicate already hides destructive buttons in the configure surfaces (see
R5); it is domain-level because the backend guards domains, not individual
doctypes.

Each button is disabled while a bulk run is in flight.

### The queue

```ts
async function runBulk(
  ids: string[],
  run: (ref: DocumentRef) => Promise<unknown>
): Promise<{ ok: string[]; failed: { id: string; error: unknown }[] }>
```

- Sequential `for…of` with `await` — no `Promise.all`. Parallel deletes on
  overlapping aggregates risk backend deadlocks and a request burst.
- Per-row `try/catch`. A 403 on one row is an expected outcome (scoped
  grants, D1), not a bug.
- Delete path: `driver.domain(d).doctype(dt).doc(id).delete()`.
- Action path: `…doc(id).action(act.key, args)`.

Flow:

1. Click Delete → `confirm({ variant: 'danger', title, message })` with the
   count. Click an action → if it has required args, open `ActionArgsDialog`
   (the reusable prompt the show page uses) to collect **one** bag; otherwise
   run immediately.
2. `bulkRunning = true` (bar disabled).
3. `runBulk(selectedIds, fn)`.
4. On finish:
   - Remove the succeeded ids from `selected`; keep the failed ones.
   - `restoreSeq += 1` → the `datasource` wrapper re-identifies → the
     surface refetches (the existing restore/refresh mechanism, L405-437).
   - Toast: `N done` on full success; `N done, M failed` (with the first
     error message) otherwise.
5. `bulkRunning = false`.

### Selection clearing (D7)

`ListView` clears `selected` when the visible set changes identity:

- **Table page.** `Table` gains an `onPageChange?: (page: number) => void`
  prop, called from its `Pagination` `onchange` (L785). `ListView` clears on
  it.
- **Grid has no pager.** The `Grid` is a virtual infinite-scroll buffer
  (`rebuild` loads page 1, `loadNextBlock` appends). Rows are only ever
  *added* below, so no visible row leaves the buffer. Nothing to clear on
  scroll — the checkbox set stays valid.
- **Sort / filter.** `ListView` already receives `onFilterChange` from the
  grid and forwards filters to the table; it clears in its own handlers.
  `rebuild()` on the grid (filter/sort change) also drops rows the user can
  no longer see, so the clear must ride the same handler.
- **Tab / view switch.** Cleared when `activeItem?.id` changes.

Cheap and conservative: clearing is always safe, keeping a hidden selection
is not.

### Grid cell-range selection (D8)

The `Grid` already has a keyboard/mouse **cell range** (`selection`,
`selRange`, L636-656) with a stats chip in the footer (sum/avg over integers
and money, L1849-1894). That is a *reading* aid, not a row selection. v1.1
keeps them apart:

- The bulk bar reads only `selected` (the checkbox set).
- The stats chip reads only `selRange`.
- A gutter click selects the whole row as a *range*; it does **not** tick
  the checkbox. Converting a range to a row selection is deferred — it would
  need an explicit "select these rows" affordance and a rule for ranges that
  span partially loaded rows.

No code change is needed for D8; it is a constraint on the bar's data source.

## Files

| File                                                              | Change                                                                                   |
| ----------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| `frontend/src/lib/table/Table.svelte`                             | `selectedActions` snippet prop + `onPageChange` prop (forward both).                     |
| `frontend/src/lib/table/types.ts`                                 | `SelectedActionsArgs<T>`.                                                                |
| `frontend/src/lib/grid/Grid.svelte`                               | `selectedActions` snippet prop only (no pager — see R1).                                  |
| `frontend/src/lib/components/primitives/data/ListView.svelte`     | Selection state, `selectable` wiring, the bar snippet, `runBulk`, clear rules, args prompt. |
| `frontend/src/lib/components/primitives/data/ListView.stories.svelte` | Play functions (below).                                                              |
| `doc/frontend/list-view.md`                                       | New section: bulk actions on the listing.                                                |

The messages (`table_selected_count`, `table_select_all_aria`,
`table_select_row_aria`) already exist. New copy (confirm title/body, the
partial-failure toast, the Clear label) goes into `frontend/messages/en.json`
first, then the other locales.

## Tests (Storybook play functions)

`ListView.stories.svelte`, against a driver fixture:

1. **BulkDeleteTwoRows.** Select two rows, click Delete, confirm, assert two
   `delete` calls fired **in order**, the selection clears, and the listing
   refetched.
2. **BulkActionNoArgs.** Select rows, click a no-arg action (the fixtures
   carry `crm.Activity.complete` and `crm.Company.convert` with `args: {}`),
   assert one `action` call per selected id.
3. **BulkActionWithArgs.** Select rows, click `crm.Deal.win`, the args prompt
   opens once, submit a date, assert one `action` call per id with the same
   bag.
4. **ActionWithUnrenderableRequiredArgHidden.** A fixture action with a
   required longtext/period arg is absent from the bar.
5. **PartialFailure.** The driver rejects one delete; assert the failed id
   stays selected and the toast reports `N done, M failed`.
6. **PageChangeClearsSelection.** Select on page 1, go to page 2, assert the
   bar is gone.

Run `pnpm test` once at the end (Vitest + the Storybook project). Run
`pnpm check` before and after.

## Risks and open points

- **R1 — Grid has no pager (resolved).** The `Grid` is a virtual
  infinite-scroll buffer: `rebuild()` loads page 1 and `loadNextBlock()`
  appends. There is no page to leave, so no `onPageChange` is needed on the
  grid. The clear rule applies to the table's `Pagination` only.
- **R2 — Header "select all" is page-scoped.** `rows.every(...)` (Grid
  L1941) and `items.every(...)` (Table L543) only reflect the current page.
  A selection carried across pages has no clear meaning. D7 (clear on page
  change) sidesteps it in v1.1; an explicit "N selected across pages" with a
  select-all-matching-filters affordance is deferred.
- **R3 — State-gated actions.** `actionStateAllowed(act, content)` gates an
  action on one document's state. Bulk cannot evaluate it per row without
  reading every selected row. v1.1 excludes `states`-bearing actions from the
  bar. Revisit if the product needs it: the queue could evaluate the gate per
  row and skip the ineligible ones, reporting them like failures.
- **R4 — Scoped grants.** `can(qualified, 'delete')` is coarse; `canScope`
  may allow some rows only. The queue treats per-row 403s as expected and
  reports them (test 5). The bar does not hide itself on scope.
- **R5 — System doctypes (resolved).** The predicate already exists:
  `isSystemDomain(doctype.domain)` from `frontend/src/lib/systemDomains.ts`
  (`core`, `iam`, `app`). Its doc comment states the intended use — *"the
  backend refuses to drop them (422), so UI surfaces hide destructive actions
  for them instead of rendering a dead button"* — and four configure surfaces
  already call it (`DomainEditor` `canDrop`, `DomainEditorsTab` `canRemove`,
  `DomainGrantsTab`, `navModel`). The bar hides **Delete** and every
  destructive action when `isSystemDomain(doctype.domain)`.

  Why the predicate is domain-level, not doctype-level: the backend has **no**
  per-doctype delete guard. `DELETE /Api/core/DocType/:id` runs the plain
  `Document::Delete` and succeeds; the assistant's `delete_doctype` tool only
  enforces draft ownership (`ensure_doctype_in_draft!`), and
  `ensure_core_edit_allowed!` guards *edits*, not deletes. A per-doctype
  predicate would therefore be a frontend invention with no backend backing.
  The domain-level rule matches the established, backend-backed precedent.

  The surface is reachable: `/core/DocType` passes the `notApi` matcher
  (`core` is a lowercase domain) and `resolveDoctype` serves the definition.
  The sidebar hides `core`/`iam`/`app` (`buildNavModel` skips them), so this
  is a deep link, not a nav path — but a deep link is enough.
  `Configure/access/accounts` (`iam`) and `Configure/currencies` (`core`) are
  the same case: their Delete stays hidden.
- **R6 — Mock driver action support (confirmed).** `MockDataSource.performAction`
  **rejects** an unregistered action (`Unknown action "…"`, L1221-1226). The
  story driver must call `onAction('complete', …)` / `onAction('convert', …)`
  / `onAction('win', …)` before the plays run. The story already wraps the
  driver to log deletes (`viewDeleteLog`, L142-193); the same wrapper gains
  an action log.

## Out of scope (explicit)

- Bulk **update** (needs a literal-value form).
- Bulk **restore** (trash mode owns it, per-row).
- An **atomic batch endpoint** (D1).
- Cross-page selection and select-all-matching-filters (R2).
- Bulk actions on kanban and calendar surfaces.
