# MB-42 — Bound Redis key cardinality for each shared cell

**Severity**: Medium
**Status**: Held for user input; no implementation remains for this item.

**Held decision:** Choose Redis isolation for each cell or explicit tenant quotas. Assign an owner to every key family.

## Evidence
- IAM uses per-session, per-account, per-app, and per-IP keys at `src/iam/redis_session.cr:31-33` and `src/iam/login_throttle.cr:11-35`.
- OAuth uses per-device and per-proof keys at `src/oauth/device_store.cr:90-97` and `src/oauth/replay_cache.cr:9-20`.
- Artifact grants use one key per capability at `src/artifact/upload_grants.cr:107-125`. Assistant cancellation uses one key per turn at `src/assistant/stream/cancel_bus.cr:11-29`.
- Cron leases use SET NX EX at `src/cron/lease.cr:10-29`. Event streams use resource-based names at `src/event/subscription_registry.cr:42-70`.
- Many patterns are already safe. Examples include `src/iam/oidc/state.cr:30-38` and `src/assistant/stream/cancel_bus.cr:53-62`.

## Memory risk
- With a fixed TTL, steady-state key count scales approximately with write rate × TTL. This is not a hard per-tenant limit.
- High-rate tenants can create many short-lived keys in a shared cell.
- Their memory use can affect other tenants before expiry.
- This review does not find that every key lacks a TTL.

## Fix plan
1. Record an architecture decision for each shared multi-tenant cell. Choose cell or Redis isolation, or explicit quotas with reconciliation.
2. Define tenant ownership for every key family before enforcement. Some keys currently use an IP, token, or turn ID.
3. Add key-count and memory metrics by managed prefix and tenant owner.
4. If quotas are chosen, record their values, enforcement behavior, and reconciliation schedule before implementation.
5. Keep the existing atomic SET EX and GETDEL patterns. Use MB-36 through MB-41 for their specific defects.

## Acceptance tests
- Drive one tenant at high write rate. Measure key count through multiple TTL windows.
- Stop writes and confirm that every TTL-bound family returns to its baseline key count.
- Verify that the existing SET EX and GETDEL patterns retain their atomic behavior.
- For quotas, test the recorded limit, tenant isolation, and orphan reconciliation.
- For isolation, confirm that one tenant's load cannot create keys in another tenant's Redis.
- Confirm that the chosen architecture decision is recorded before enforcement code lands.
