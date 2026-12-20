# MB-37 — Remove stale IDs from Redis secondary index sets

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/iam/redis_session.cr:226-258` writes and expires the primary session hash. `src/iam/redis_session.cr:260-269` adds its ID to account and app sets and refreshes their TTLs.
- `src/iam/redis_session.cr:363-390` resets only the session-hash TTL during rotation. The call at `src/iam/redis_session.cr:399-414` passes no index keys.
- `src/iam/redis_session.cr:449-464` runs DEL before the account and app SREM commands. A crash between them leaves a stale ID.
- `src/iam/enroll_token.cr:49-64` expires both the token hash and account set. Normal deletion at `src/iam/enroll_token.cr:97-101` only deletes the hash.

## Memory risk
- New creates refresh a set TTL while old IDs remain in that set. Stale IDs can therefore outlive their primary records.
- Rotation can let a session outlive its index TTL. Revocation can then miss a live session.
- Stale members consume memory and increase revocation work.

## Fix plan
1. Use one Lua script for session deletion. Read the account and app fields, delete the hash, and remove both memberships.
2. Use the same delete pattern for enroll tokens. Remove the token from its account set on every deletion path.
3. Extend rotation to refresh the related index TTLs with the session TTL. Keep this required cross-key update atomic.
4. Add reconciliation for account, app, and enroll sets. Remove an ID when its primary key is absent.
5. Run reconciliation before revocation enumeration and on a schedule. Do not delete a whole set during concurrent writes.

## Acceptance tests
- Simulate a crash after DEL and before SREM. Confirm that recovery reconciliation removes the orphan ID.
- Delete session and enroll records through every path. Confirm that no secondary member remains.
- Rotate a session. Confirm that its primary and index TTLs remain aligned and revocation still finds it.
- Expire primary records while new creates refresh their sets. Confirm that reconciliation removes only stale IDs.
- After writes stop and TTLs expire, confirm that set and key counts return to baseline.
