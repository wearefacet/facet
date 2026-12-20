# MB-35 — Bound discovery payload pages

**Severity:** Medium
**Status**: Held for user input; no implementation remains for this item.

**Held decision:** Choose payload pagination or a bounded full snapshot and check SDK compatibility.

## Evidence
- `Discovery.build` creates a schema entry for every reached doctype at `src/app/discovery.cr:51-79`.
- The final payload contains the full `doctypes` map at `src/app/discovery.cr:100-108`.
- Wildcard expansion builds a full reached-doctype hash at `src/app/discovery.cr:140-176`.
- `live_definitions` uses `query_all` without a limit at `src/app/discovery.cr:252-268`.
- The cache serializes the full payload at `src/app/discovery_cache.cr:207-214`. The route writes that body at `src/iam/routes.cr:575-584`.
- The SDK method sends only the role option and requests one discovery response at `packages/sdk/src/client.ts:585-601`.

## Memory risk
- The reached hash, schema map, JSON string, and cached body can all grow with the schema snapshot.
- No payload byte bound stops that growth before caching or response writing.
- Process-cache eviction is separate. Cross-link `MB-49` owns that issue.

## Fix plan
- Walk reached doctypes in deterministic keyset batches. Include wildcard and composition expansion.
- Add keyset batches to `live_definitions` instead of one unbounded `query_all`.
- Build one doctype page under a configured byte budget. Use a cap-plus-one probe for `next_cursor`.
- Never serialize the full snapshot before applying the byte bound.
- Return a documented limit error when one doctype exceeds the byte budget.
- Thread the cursor through the route, cache key, ETag, and SDK method.
- Leave cache eviction policy to `MB-49`.

## Acceptance tests
- Use a small byte budget and `cap + 1` doctypes. Assert page 1 stays within budget.
- Assert `next_cursor` returns the remaining doctypes without duplicates.
- Assert wildcard definition reads use bounded keyset batches.
- Assert one oversized doctype returns the documented error and caches no over-budget body.
- Assert SDK cursor round trips and page-specific ETag revalidation work.
- Leave process-cache eviction cases to `MB-49`.
