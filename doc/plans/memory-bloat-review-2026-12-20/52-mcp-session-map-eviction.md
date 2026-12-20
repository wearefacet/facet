# MB-52 — Remove idle MCP session semaphores

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/mcp/dispatch.cr:107-121` keeps one semaphore channel per session id in a class-variable hash.
- No deletion path exists for `@@semaphores` in `src/mcp/dispatch.cr:107-128`.
- `src/mcp/dispatch.cr:122-127` releases each acquired slot in `ensure`.
- `src/mcp/routes.cr:219-241` wraps each tool call in this per-session slot.
- Global waiter bounding belongs to MB-45, not to this issue.

## Memory risk
- Every distinct session id leaves a channel and its slot tokens in the hash.
- Sequential short-lived sessions can grow the map for the process lifetime.
- Correct slot release does not release the semaphore object itself.

## Fix plan
1. Replace the raw channel entry with a mutex-protected entry that counts active users and waiters.
2. Register a user before waiting for a slot.
3. Release the slot and decrement the user count in `ensure`.
4. Delete the hash entry at zero users while holding the same mutex. Never delete an entry with active users or waiters.

## Acceptance tests
- Run many sequential session ids and assert that the semaphore map returns to zero.
- Hold active calls and waiters and assert that their entry is not deleted early.
- Verify the per-session cap and slot release on success and exception.
- Reuse a session id after eviction and assert that a correct fresh semaphore is created.
- Run concurrent acquire/release cycles and assert no negative count or stranded waiter.
