# MB-20 — Paginate agent metadata collections

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/agent_tools/discover.cr:75-91` reads every live domain with `query_all`. `src/agent_tools/discover.cr:94-131` reads every doctype in a domain the same way.
- Both handlers return complete arrays and expose no limit or continuation cursor.
- `src/assistant/domain_builder/tools/read_tools.cr:20-71` repeats the unbounded domain and doctype reads.
- `src/assistant/domain_builder/tools/read_tools.cr:217-245` and `src/assistant/domain_builder/tools/read_tools.cr:278-308` read all document-view and collection-view metadata rows.

## Memory risk
Metadata row counts determine the size of the database result, Crystal arrays, and JSON payload. Neither agent surface offers a continuation. A large core metadata set therefore grows one call without a bound.

## Fix plan
- Add one keyset pagination helper for metadata queries with a maximum limit and a `limit + 1` probe.
- Add `limit`, `cursor`, `next_cursor`, and `has_more` to the affected tool schemas and payloads.
- Use the helper in both the discover tools and domain-builder read tools.
- Keep the existing filters and deterministic `id` ordering.

## Acceptance tests
- Each affected collection returns a bounded first page when more rows exist.
- Following cursors returns every row once in stable order.
- Domain, doctype, parent, and draft filters keep their current meaning.
- The final page sets `has_more` to false and `next_cursor` to null.
- Existing single-item metadata reads remain unchanged.
