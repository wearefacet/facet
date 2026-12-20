# MB-26 — Page REST sidecar lists

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- The REST route calls `SidecarHandler.list` without paging arguments at `src/http/rest_routes.cr:345-350`.
- The handler defaults to page 1 and 1,000 items at `src/document/sidecar_handler.cr:98-112`.
- The handler forwards both values to `Document::List` at `src/document/sidecar_handler.cr:136-142`.
- The agent tool already passes caller paging values at `src/agent_tools/sidecar.cr:112-127`.
- The shared REST writer assumes offset zero at `src/http/rest_routes.cr:699-716`.

## Memory risk
- REST row materialization is capped at 1,000 rows. This is not an unbounded row read.
- The defect is failure of the strict pagination requirement. Callers cannot reach row 1,001.
- The fixed ETag assumptions also block safe page support at `src/http/rest_routes.cr:324-340`.

## Fix plan
- Parse the shared list paging parameters in the REST sidecar route.
- Pass `page` and `items_per_page` to `SidecarHandler.list`.
- Include the page and page size in the ETag input.
- Update count and `more` handling for a nonzero page offset.
- Keep the existing host and sidecar authorization gates unchanged.

## Acceptance tests
- Create 1,001 sidecars for one host. Request two pages with a cap of 1,000.
- Assert 1,000 rows on page 1 and one row on page 2. Assert no duplicates.
- Assert correct `count` and `more` values on both pages.
- Assert different pages cannot satisfy each other's ETag revalidation.
- Retain agent paging and authorization regression specs.
