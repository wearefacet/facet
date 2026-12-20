# MB-40 — Evict active-account metrics state without a scrape

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/metrics_collectors.cr:133-149` defines the shared `metrics:active_accounts` sorted set and the process-local `@@last_touch` hash. Neither has eviction at declaration.
- `src/metrics_collectors.cr:154-170` adds accounts with ZADD. It sets no key TTL.
- `src/metrics_collectors.cr:175-187` trims Redis members older than seven days only during collection.
- `src/http/metrics_route.cr:69-76` calls that collection during a metrics scrape.
- `src/metrics_collectors.cr:190-193` and `src/metrics_collectors.cr:249-252` mark local reset as spec support. No production eviction clears `@@last_touch`.

## Memory risk
- A Redis key can retain members indefinitely when no scrape runs.
- Scraping bounds members by recent activity, not by a hard account-count limit.
- Each process retains every touched account ID in `@@last_touch` until a spec reset or restart.

## Fix plan
1. Add scheduled Redis maintenance that runs without an HTTP scrape. Trim members older than the existing seven-day window.
2. Set a key TTL slightly longer than seven days on each touch. Use one Lua script for ZADD and EXPIRE.
3. Add a process-local sweep for `@@last_touch`. Remove entries older than the 60-second touch interval.
4. Keep the existing touch throttle and count windows unchanged.

## Acceptance tests
- Touch accounts and run no scrape. Confirm that scheduled maintenance still trims old members.
- Confirm that every live Redis key has a TTL and expires after touches stop.
- Touch many accounts and let them idle. Confirm that local entries are evicted without `reset!`.
- Verify the 5m, 1d, and 7d counts and the 60-second ZADD throttle.
- After expiry and local eviction, confirm that Redis key count and process hash size return to baseline.
