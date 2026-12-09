# GRID-02 — Starter offers 4 layouts; several doc entries still list three

- **Severity:** low
- **Class:** docs drift (re-observation)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/lib/components/primitives/data/CollectionViewStarter.svelte:36-61`, `doc/backend/collection-view.md:3`, `doc/backend/collection-view.md:208-217`, `doc/backend/doctype-system.md:85-87`, `doc/project-structure.md:1163`, `doc/frontend/list-view.md:3-6`, `site-docs/src/content/docs/build/first-hour/first-domain.md:324-325`, `site-docs/src/content/docs/build/model/in-files/domain-files.md:138`, `site-docs/src/content/docs/reference/filter-operators.md:159`

## Reported problem

Re-observation (original in external QA repo `findings/INDEX.md`). One-liner: "starter offers 4 layouts (Table/Kanban/Calendar/Grid) vs docs' 3 — re-obs in F02; `collection-view.md` was aligned (F10-N4) but the `features/` inventory entries still say three." The zero-views starter screen offers four surface cards, while a set of doc entries still names only three (or two) layouts.

## Verification

The code offers four surfaces. `CollectionViewStarter.svelte` builds one card per entry in `cards` — `table`, `kanban`, `calendar`, `grid` (`CollectionViewStarter.svelte:36-61`) — and renders one button per card (`:83-143`). The surface type is `'table' | 'calendar' | 'kanban' | 'grid'` (`frontend/src/lib/collectionView/types.ts:16-17`).

The primary concern doc is aligned. `doc/backend/collection-view.md:3` says "Four surfaces exist: **table** … **calendar** … **kanban** … **grid**", and the starter section `doc/backend/collection-view.md:208-217` says "one card per surface (table, kanban, calendar, grid)". `doc/frontend/list-view.md:22-35` (the starter section) also names all four, as do the site-docs pages `build/model/views/lists-boards-calendars.md` (frontmatter description and "Create a view" step), `use/finding/lists-and-views.md`, `reference/glossary.md`, and `use/index.mdx`.

The stale entries that still under-count, with exact locations:

1. `doc/backend/doctype-system.md:85` — the `core.CollectionView` seed row: "saved **listing** surfaces (table/calendar) shown as tabs" — names two, misses kanban and grid.
2. `doc/backend/doctype-system.md:87` — the DocumentView/CollectionView confusion note: "how a doctype *listing* renders as tabs (`surface: table\|calendar`)" — names two.
3. `doc/project-structure.md:1163` — the concern-docs index row for `backend/collection-view.md`: "saved listing surfaces (table/kanban/grid)" — names three, misses calendar.
4. `doc/frontend/list-view.md:5` — the doc's own intro: "`ListView` owns the saved-view tab strip and picks the surface (table, calendar, kanban)" — names three, misses grid. (The same file's starter section at L22-35 is aligned; only the intro drifted.)
5. `site-docs/src/content/docs/build/first-hour/first-domain.md:324-325` — Related link: "table, kanban, and calendar views beyond the starter" — names three.
6. `site-docs/src/content/docs/build/model/in-files/domain-files.md:138` — "One file per shared list view: a table, kanban, or calendar configuration" — names three.
7. `site-docs/src/content/docs/reference/filter-operators.md:159` — Related link: "Lists, filters and saved views (table, kanban, calendar)" — names three.

Not stale, checked and excluded: `doc/frontend/chat.md:17` says the chat `ViewPreviewCard` shows "a collection surface (table/calendar)" — that matches the component, whose parser rejects `kanban` for the chat preview (`frontend/src/lib/assistant/ui-tools.spec.ts:50-54` asserts the rejection). The site-docs `inventory.yml` DOM-29 entry ("Collection view starter screen", `site-docs/inventory.yml:279-281`) carries no surface count.

This is a docs-only fix; no code or data changes. All edits are safe for deployed instances — docs under `doc/` and `site-docs/` describe present reality, and the present reality is four surfaces.

## Veracity

The code part holds: the starter offers exactly four cards. The drift part holds: seven doc entries under-count the surface set — two name two surfaces, five name three. The report's phrase "the `features/` inventory entries" is loose; the stale entries live in the backend seed table, the concern-doc index, the list-view intro, and three site-docs pages, not in a single "features inventory". The claim that `collection-view.md` was aligned holds (`doc/backend/collection-view.md:3`, `:208-217`). Verdict: CONFIRMED.

## How to repeat

1. 🖎 Open any doctype listing that has zero saved collection views — the starter screen renders (`ListView.svelte` mounts `CollectionViewStarter` when `views.length === 0`).
2. 🖎 Four cards render: Table, Kanban, Calendar, Grid (`CollectionViewStarter.svelte:36-61`).
3. 🖎 Read `doc/backend/doctype-system.md:85` or `doc/frontend/list-view.md:5` — the listed surfaces do not match the four the starter offers.

## Fix options

1. **Docs-only: align every stale entry to four surfaces.** Edits needed:
   - `doc/backend/doctype-system.md:85` — "(table/calendar)" → "(table/calendar/kanban/grid)".
   - `doc/backend/doctype-system.md:87` — "`surface: table\|calendar`" → "`surface: table\|calendar\|kanban\|grid`".
   - `doc/project-structure.md:1163` — "(table/kanban/grid)" → "(table/calendar/kanban/grid)".
   - `doc/frontend/list-view.md:5` — "(table, calendar, kanban)" → "(table, calendar, kanban, grid)".
   - `site-docs/src/content/docs/build/first-hour/first-domain.md:324-325` — "table, kanban, and calendar views" → add grid.
   - `site-docs/src/content/docs/build/model/in-files/domain-files.md:138` — "a table, kanban, or calendar configuration" → add grid.
   - `site-docs/src/content/docs/reference/filter-operators.md:159` — "(table, kanban, calendar)" → add grid.
   For the site-docs pages, run the build gate afterwards (`npm run build` inside `site-docs/`). Trade-off: none of substance — pure text alignment.
2. **Do nothing.** Trade-off: the site-docs tutorial (`first-domain.md`) and the file-format reference (`domain-files.md`) keep telling new authors the product has three layouts, which contradicts the screen in front of them. The `domain-files.md` line is the worst of the set: it defines what a `collection_views/{slug}.yml` file may contain.

**Recommendation:** Option 1 — seven one-line text edits remove every contradiction between the starter screen and the docs, and the site-docs build gate verifies the three site-docs pages.
