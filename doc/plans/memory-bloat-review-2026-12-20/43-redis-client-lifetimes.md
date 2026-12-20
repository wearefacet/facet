# MB-43 — Close per-call Redis clients

**Severity**: High
**Status**: Partially implemented. Per-call client cleanup is complete; the finite long-lived pool maximum and its enforcement spec remain.

**Held decision:** Approve a finite Redis pool maximum for long-lived clients.

## Evidence
- `src/iam/redis.cr:8-25` returns a fresh client. Its contract tells callers to close it.
- `lib/redis/src/client.cr:34-56` defaults to one initial connection and `max_pool_size = 0`.
- `lib/db/src/db/pool.cr:74-87` builds the initial connections eagerly. Zero means no maximum at `lib/db/src/db/pool.cr:7-18`.
- `lib/redis/src/client.cr:180-193` shows that `close` closes the client pool.
- `src/oauth/code_store.cr:87-127` creates clients in `issue` and `consume` without `ensure` cleanup.
- `src/iam/login_throttle.cr:39-65` also uses unclosed clients. `src/iam/redis_session.cr:127-132` returns a fresh factory client.
- `src/oauth/replay_cache.cr:32-43` provides the correct `begin`/`ensure`/`close` pattern.

## Memory risk
- An abandoned client can keep its pool and sockets reachable until garbage collection runs.
- Repeated calls can accumulate heap objects and Redis connections under load.
- The unlimited pool default removes a second line of defense for long-lived clients.

## Fix plan
1. Add a `Facet::Redis.with_client` helper that closes the client in `ensure`.
2. Migrate every per-call factory user to that helper. Keep subscriber-owned clients explicit.
3. Audit the other factory call sites. Set a finite pool maximum for long-lived clients with concurrent checkouts.

## Acceptance tests
- Count creates and closes for success and exception paths in `CodeStore` and `LoginThrottle`.
- Run concurrent per-call work and assert that open connections return to the baseline.
- Assert that subscriber clients remain open for their intended lifetime.
- Assert that a configured finite Redis pool maximum is enforced.
- Keep the `ReplayCache` cleanup spec as the reference case.
