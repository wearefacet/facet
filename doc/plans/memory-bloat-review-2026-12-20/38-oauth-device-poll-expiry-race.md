# MB-38 — Prevent device polls from recreating expired hashes

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/oauth/token.cr:212-216` reads the device record before poll handling. The pending branch calls `record_poll` at `src/oauth/token.cr:241-258`.
- `src/oauth/device_store.cr:361-366` implements `record_poll` as a bare HSET. It has no existence check and sets no TTL.
- `src/oauth/device_store.cr:412-421` requires several mandatory fields when reading a record. A recreated poll-only hash is invalid, but Redis still retains it.
- `src/oauth/device_store.cr:174-187` already shows the atomic issue pattern. `src/oauth/device_store.cr:245-255` guards `slow_down` with an existence check.

## Memory risk
- The key can expire after the read and before HSET.
- HSET then creates a new hash with only `last_poll_at` and no TTL.
- Each raced device code can leave one permanent key. Many codes can therefore grow Redis memory.
- The missing mandatory fields prevent this hash from becoming a valid grant.

## Fix plan
1. Replace the bare HSET with a per-key Lua script. Return without writing when the device key does not exist.
2. Update `last_poll_at` only inside that existence check. Preserve the existing TTL on a live record.
3. Return a missing-record result to the token endpoint. Answer `expired_token` instead of `authorization_pending`.
4. Keep the existing guarded `slow_down` script. Apply the same missing-record result to its caller.

## Acceptance tests
- Pause after the record read. Expire the key, then poll. Confirm that no key exists afterward.
- Poll a live record. Confirm that `last_poll_at` changes and the original TTL remains present.
- Race many polls with expiry. Confirm that the device-key count never grows after expiry.
- Poll an unknown code. Confirm an `expired_token` response and no new hash.
- Run the same expiry race against `slow_down`. Confirm that it also creates no key.
