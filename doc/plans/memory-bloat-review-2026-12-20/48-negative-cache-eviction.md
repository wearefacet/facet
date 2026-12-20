# MB-48 — Evict stale negative-cache entries

**Severity:** High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/doctype/definition_store.cr:89-149` stores hits and keyed misses in two process-wide hashes.
- `src/doctype/definition_store.cr:107-135` checks TTL only when the same key is read.
- `src/iam/role_store.cr:65-125` gives the role cache the same hit, miss, and lazy-TTL shape.
- `src/main.cr:358-370` installs both process caches for the server.
- `src/document/read.cr:62-68` passes request-derived doctype names into the definition store.
- `clear` and `clear_key` exist, but no capacity limit or global expired-entry sweep appears in these implementations.

## Memory risk
- An expired key remains stored when no later read touches that key.
- Unique unknown doctype names can grow the negative-entry hash.
- Cached definition JSON and role JSON have no entry-count or byte bound.

## Fix plan
1. Add a shared bounded TTL-cache implementation for both process caches.
2. Set separate hit and miss capacity limits. Evict the least-recently-used entry on insert.
3. Add periodic expired-entry sweeping so untouched keys leave memory after TTL.
4. Preserve explicit `clear` and `clear_key` invalidation.

## Acceptance tests
- Insert more unique hits and misses than each cap and assert both bounds.
- Advance the clock past TTL without rereading a key. Run the sweep and assert removal.
- Request unknown doctype names and assert that negative entries cannot grow without bound.
- Verify that fanout `clear_key` still removes both a hit and a miss.
- Verify that a fresh load after expiry returns current database state.
