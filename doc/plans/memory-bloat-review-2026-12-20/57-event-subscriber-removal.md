# MB-57 — Remove stale event subscribers

**Severity:** Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/replication/registry.cr:103-120` replaces the desired binding map on rebuild.
- `src/replication/manager.cr:220-229` and `src/hooks/manager.cr:217-256` iterate current domains and ensure additions.
- `src/event/manager.cr:218-233` adds a missing domain subscriber. Full stop alone clears the map at `src/event/manager.cr:173-181`.
- `src/event/subscription_registry.cr:119-129` appends deduplicated dispatch records. Dispatch iterates them at `src/event/subscription_registry.cr:89-105`.
- `src/event/subscriber/stream.cr:564-597` removes channel names from `@channels`, but invokes wiring only for additions.
- `src/event/subscriber/stream.cr:47-68,86-105,157-171` shows the retained Redis client and supervised fibers.

## Memory risk
- A domain removal can leave its subscriber, Redis client, fibers, and dispatch blocks reachable.
- A channel removal leaves its dispatch registration even though the stream channel name is removed.
- This review does not claim that removed names remain in `@channels`; lines 580-583 delete them.

## Fix plan
1. Add a central removal API to `Event::Manager` for domain subscribers and dispatch records.
2. Call it from replication and hooks reconciliation when the desired domain set shrinks.
3. Add channel-removal wiring for channel-only diffs.
4. Stop and join subscriber fibers before closing the subscriber Redis client. Delete all owner references.

## Acceptance tests
- Start two domains and remove one. Assert subscriber removal, fiber termination, client close, and dispatch removal.
- Remove one channel from a live domain and assert that its dispatch handler is no longer called.
- Assert that remaining domains and channels keep their existing wiring.
- Re-add a removed domain and channel and assert one fresh subscriber and registration.
- Verify idempotent full stop and confirm that removed names leave `@channels`.
