# MB-49 — Bound app discovery cache memory

**Severity**: Medium
**Status**: Held for user input; no implementation remains for this item.

**Held decision:** Choose payload pagination or a bounded full snapshot and check SDK compatibility.

## Evidence
- `src/app/discovery_cache.cr:58-71` stores a full serialized body for each `(app_id, role_id)` key.
- `src/app/discovery_cache.cr:49-54` limits one entry per pair, but sets no count or byte capacity.
- `src/app/discovery_cache.cr:81-99` removes a stale entry only when that key is fetched.
- `src/app/discovery_cache.cr:123-152` already evicts matching app and role keys.
- `src/app/discovery_cache.cr:154-163` bumps the global generation without sweeping old bodies.
- Payload-size risk is tracked in [MB-35](35-app-discovery-payload-bound.md).

## Memory risk
- Large bodies across many valid app-role pairs can exceed the process memory budget.
- Generation-stale and TTL-expired bodies remain when their keys are never read again.
- A pair-count limit alone would not bound the bytes held by large payloads.

## Fix plan
1. Add a configured byte capacity and an LRU eviction policy.
2. Set a maximum cacheable body size. Bypass or evict larger bodies.
3. Clear all entries on a global generation bump because every older entry is stale.
4. Sweep expired entries periodically. Preserve app-role invalidation and ETag behavior.

## Acceptance tests
- Fill the cache past its byte cap and assert that LRU eviction restores the bound.
- Submit an oversized body and assert that it does not remain cached.
- Bump the generation and assert that all old bodies leave the store.
- Expire an untouched entry and assert that the sweep removes it.
- Verify app-role invalidation, gate-before-ETag behavior, and the MB-35 payload cases.
