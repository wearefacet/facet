# MB-21 — Batch search doctype enumeration

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/search/query.cr:147-175` reads every live `core.DocType` row with `query_all`. It then fetches definitions and builds a contribution for every readable doctype.
- `src/search/query.cr:286-295` creates one search branch per contribution. `src/search/query.cr:332-345` applies the overall row cap only to the final hit query.
- `src/search/query.cr:18-23` sets per-doctype and overall hit caps. These caps do not bound doctype enumeration or statement construction.
- `src/rbac/read_enforcer.cr:465-503` also reads all live doctype rows before it filters them for the caller.

## Memory risk
Doctype count drives the row array, definition objects, contribution array, SQL text, and bind parameters. Search hit caps run too late to bound those allocations. App-wide search builds statements for each database group.

## Fix plan
- Read doctype rows in keyset batches. Push domain and preview filters into the SQL where possible.
- Build and run search in bounded contribution batches. Merge only the best overall hits after each batch.
- Change the RBAC enumeration consumer to use the same batched callback or iterator.
- Do not silently truncate the doctype set. This plan does not add a search-result cursor; that remains issue 28.

## Acceptance tests
- Thousands of doctypes require bounded enumeration batches and bounded statement batches.
- Domain, app-wide, preview, and RBAC-filtered searches return the same ranked hits as before.
- The overall hit cap remains 25 and the per-doctype cap remains 5.
- A batch boundary does not duplicate or drop a hit.
- No search-result cursor behavior changes in this issue.
