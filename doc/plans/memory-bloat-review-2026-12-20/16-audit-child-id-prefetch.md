# MB-16 — Remove the audit child-ID prefetch

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/audit/list.cr:503-525` walks every aggregate child doctype. It calls `readable_child_ids` and builds one `IN` placeholder per returned ID.
- `src/audit/list.cr:570-592` runs `query_all` for every readable child ID under the parent. It applies no row limit.
- `src/audit/list.cr:516-525` stores all IDs in the SQL string and bind-parameter array before the mutation page query runs.
- `src/audit/list.cr:614-676` applies `LIMIT` and `OFFSET` only when it reads the mutation page.

## Memory risk
One parent with many children creates a large ID array, a large SQL string, and a large bind array. This work happens before the mutation page limit. It can also exceed database bind-parameter limits.

## Fix plan
- Replace the child-ID prefetch and `IN` list with an `EXISTS` subquery or join against `projections`.
- Reuse the existing child RBAC scope clauses in that subquery.
- Apply the mutation ordering, limit, and offset in the same query.
- Preserve the current tombstone and non-disclosure behavior.

## Acceptance tests
- A parent with more children than the page cap does not build an ID-sized `IN` list.
- The aggregate feed returns the same visible rows and order as before.
- Denied children stay absent. Existing tombstone cases keep their current results.
- Later pages have no duplicates or gaps.
- The page query no longer calls the unbounded `readable_child_ids` query.
