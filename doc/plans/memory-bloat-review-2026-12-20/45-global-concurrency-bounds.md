# MB-45 — Reject excess global concurrent work

**Severity**: High
**Status**: Held for user input; no implementation remains for this item.

**Held decision:** Approve global HTTP/MCP active-work and waiter limits, the rejection status, and WebSocket/SSE accounting.

## Evidence
- `src/http/server.cr:77-110` registers middleware and a request-body limit, but no global admission limit.
- `lib/kemal/src/kemal/init_handler.cr:27-46` counts in-flight requests. It does not reject excess work.
- `src/mcp/dispatch.cr:107-128` creates one waiting semaphore per session id.
- `src/mcp/dispatch.cr:113-127` makes requests above the per-session cap wait.
- `src/mcp/routes.cr:209-241` runs tool dispatch inside that per-session slot.
- The request-body cap at `src/http/server.cr:110` is an existing safeguard for body memory only.

## Memory risk
- Excess HTTP requests can retain fibers, stacks, and database checkouts.
- Many session ids can each fill their own MCP slots at the same time.
- Excess MCP requests wait without a global bound on waiter count.

## Fix plan
1. Add global HTTP admission before expensive middleware.
2. Configure maximum active work and maximum waiters. Return `429` or `503` when both are full.
3. Add a global MCP dispatch limit across all session ids. Keep the per-session limit.
4. Account for long-lived WebSocket and SSE requests separately from short HTTP work.

## Acceptance tests
- Hold the global HTTP limit with slow requests and assert that the next request is rejected.
- Fill the waiter bound and assert that no additional waiter is accepted.
- Use many MCP session ids below each local cap and assert that the global cap still holds.
- Assert that excess global MCP calls fail instead of waiting without bound.
- Verify slot release on success and error, and verify unchanged WebSocket admission behavior.
