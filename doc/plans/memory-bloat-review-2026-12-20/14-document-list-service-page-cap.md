# MB-14 — Enforce the document list page cap in the service

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/http/list_request.cr:28-30` sets `MAX_ITEMS` to 1000. `src/http/list_request.cr:91-97` clamps only `HTTP::ListRequest`.
- `src/document/list.cr:130-148` accepts `items_per_page` from every caller. `src/document/list.cr:218-220` checks the offset but not an upper page-size bound.
- `src/document/list.cr:761-850` uses that value as the SQL `LIMIT` and materializes each full projection.
- `src/document/lua_document_helpers.cr:339-351` passes the Lua value directly. `src/assistant/domain_builder/tools/read_tools.cr:145-153` passes the tool `limit` directly.

## Memory risk
An internal caller can request a page much larger than the HTTP cap. The HTTP clamp does not protect this path. Large `content`, `links`, and `meta` values then stay in Crystal objects before masking.

## Fix plan
- Enforce one maximum page size in `Document::List.call` before `list_page`.
- Return a 422 for a value above that maximum. Keep the existing HTTP clamp for compatibility.
- Reuse the service error in the Lua and domain-builder callers. Do not add separate caller-specific caps.
- Keep the count cap separate from the page-size cap.

## Acceptance tests
- A direct service call above the cap returns 422 and runs no projection query.
- A call at the cap succeeds. An HTTP value above the cap keeps its current clamp.
- Lua and domain-builder calls cannot materialize more than the cap.
- Existing filter, sort, and offset behavior stays unchanged.
