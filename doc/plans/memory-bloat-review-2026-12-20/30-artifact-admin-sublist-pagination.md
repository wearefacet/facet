# MB-30 — Paginate artifact admin sub-lists

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- Both admin sub-lists use `SUB_LIST_CAP = 500` at `src/artifact/admin.cr:81-85`.
- Grants run a scalar count and a capped row query at `src/artifact/admin.cr:149-181`.
- References do the same at `src/artifact/admin.cr:197-235`.
- The routes accept no page or cursor. They return only `count` and `more` at `src/artifact/routes.cr:554-583`.

## Memory risk
- Row materialization is capped at 500 rows for each sub-list.
- The counts return one scalar. They do not build a Crystal row array.
- The defect is failure of the strict pagination requirement. `more` does not provide continuation.

## Fix plan
- Add a grant keyset cursor for `created_at DESC, id DESC`.
- Add a reference keyset cursor for `last_reference_at DESC, resource_id DESC`.
- Fetch `SUB_LIST_CAP + 1` rows and return `next_cursor` when the probe finds a row.
- Parse and return the cursor in both admin routes.
- Keep totals scalar. Do not replace them with ID or row arrays.

## Acceptance tests
- Create 501 grants. Assert page 1 returns 500 and page 2 returns one.
- Create 501 references. Assert the same continuation behavior.
- Assert equal timestamps use the ID tie-breaker without duplicates.
- Assert exactly 500 rows produce no next cursor.
- Retain operator authorization and tombstoned-artifact specs.
