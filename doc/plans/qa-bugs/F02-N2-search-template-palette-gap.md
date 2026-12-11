# F02-N2 — Doctypes without a `search` template are invisible to the palette, visible to the list filter

- **Severity:** low (white)
- **Class:** two surfaces disagree, no user-facing signal
- **Area:** backend — `src/search/query.cr` (palette), `src/document/search.cr` (staged corpus)
- **Status:** FIXED (2026-12-11) — the palette includes template-less doctypes and matches the staged folded-`display_name` corpus with the same folded, LIKE-escaped probe the list filter uses.

## Finding

`GET /Api/search` and `GET /Api/:domain/search` (the command palette) skip every doctype with no `search` template. The write path stages a folded-`display_name` corpus for exactly those doctypes (B-115), and the list filter `filters[search]=…` finds the rows. A builder who authors his own domain without a `search` template gets 200 + zero results from the palette, with no hint. The gate is documented ("the template is the searchability flag"), but the two read surfaces disagree.

## Observed vs expected

- Observed (F02 repro): row created on a template-less doctype. List filter `filters[search]=coffee` → `meta.count = 1`. `/Api/shop/search?q=coffee` → 0. `/Api/search?q=coffee` → 0.
- Expected: the palette matches the list filter on the staged corpus, or the exclusion is visible to the builder.

## Source confirmation

- `src/search/query.cr:141-171` — `collect()` walks every registered doctype, then drops the ones without a search template: line 166-167, `search = definition.search; next if search.nil? || search.empty?`. The palette statement only covers the surviving contributions.
- The fallback corpus exists on the write side. Specs confirm both halves: `spec/document/list_spec.cr:1162-1166` — "falls back to id and display_name matching on a doctype with no search template (B-115)"; `spec/artifact/purge_spec.cr:192-196` — "No `search` template: the fallback corpus is the folded display_name (B-115)" and the staged `search` column holds the folded display name.
- So the data is present; only the palette's doctype collection refuses it.

## Fix direction (not implemented)

Include template-less doctypes in `collect()` against the staged corpus (consistent with the list filter), or surface the exclusion to the builder (check warning or tooling note).

## Evidence

- Repro in the finding: `POST /Api/shop/Product` with a template-less doctype; list filter finds 1; both palette routes return 0.
- Full write-up: `F02-catalog-day/evidence/branch-0.2.7-2026-12-10/F02-N2-search-template-gate.md` (QA workspace; not in this tree).
