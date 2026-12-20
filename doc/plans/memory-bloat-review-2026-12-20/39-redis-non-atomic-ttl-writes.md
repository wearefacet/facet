# MB-39 — Make Redis writes and TTL assignment atomic per key

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/oauth/code_store.cr:87-100`, `src/artifact/upload_grants.cr:117-125`, `src/iam/redis_session.cr:226-269`, `src/iam/enroll_token.cr:49-64`, and `src/iam/login.cr:347-364` separate writes from EXPIRE.
- `src/iam/login_throttle.cr:54-59`, `src/oauth/rate_limiter.cr:113-118`, and `src/oauth/routes.cr:702-708` use INCR before a first-hit EXPIRE. Later hits do not repair a missing TTL.
- `src/iam/pwd_change_token.cr:55-75` reads a hash and later writes it. Expiry between those commands lets HSET recreate a partial hash without a TTL.
- Safe patterns already exist at `src/iam/oidc/state.cr:30-38`, `src/cron/lease.cr:25-30`, and `src/oauth/device_store.cr:174-187`.

## Memory risk
- A crash can leave a written key without its intended expiry.
- A read-write expiry race can recreate an expired hash.
- A persistent counter never reaches the later first-hit repair branch.
- These keys can accumulate at the write rate without a lifetime bound.

## Fix plan
1. Add small per-key Lua helpers for hash creation and EXPIRE. Write all fields and the TTL in one script.
2. Use one Lua script for INCR and TTL repair. Check TTL on every hit and set it only when missing.
3. Move password-change consumption into one guarded Lua script. Never recreate a missing key.
4. Keep independent keys in separate scripts. Do not add unnecessary cross-key transactions.
5. Leave the safe SET EX, SET NX EX, and GETDEL patterns unchanged.

## Acceptance tests
- Seed the old post-write, pre-EXPIRE state after a simulated crash. Confirm that the next counter hit repairs its TTL.
- Inject failure around each new script call. Confirm that no caller-visible write lacks its TTL.
- Expire a password-change key between its former read and write. Confirm that consumption creates no replacement key.
- Verify first and later counter hits. Confirm that valid existing TTLs are not extended.
- After writes stop, wait for expiry and confirm that key counts return to baseline for every changed prefix.
