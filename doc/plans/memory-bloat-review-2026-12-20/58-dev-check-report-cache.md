# MB-58 — Evict development check reports

**Severity**: Low
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed. Development-only.

## Evidence
- `src/dev/check_report.cr:69-107` stores reports and import failures in one global domain-keyed hash.
- No capacity eviction appears in `src/dev/check_report.cr:69-117`.
- `src/dev/check_report.cr:120-123` marks full clearing as a spec-isolation aid.
- `src/dev/domain_watcher.cr:280-292` removes child tracker state but explicitly keeps the domain's last synced state.
- Bundle removal does not call a check-report deletion method in `src/dev/domain_watcher.cr:280-292`.
- `src/dev/domain_watcher.cr:136-142` and `src/dev/check_report.cr:243-246` restrict this path away from production.

## Memory risk
- Development-only domain churn can leave old reports and import failures in the hash.
- Bundle removal does not release the associated report.
- Large validation details can remain reachable with each stored entry.

## Fix plan
1. Delete the check-report entry when its bundle is removed and no other child uses that domain.
2. Add a small development-only entry cap with LRU eviction for domain renames and churn.
3. Keep watcher tracker cleanup separate from report cleanup.
4. Preserve the production route and watcher guards.

## Acceptance tests
- Record a report, remove its bundle, and assert that the report fetch returns nil.
- Keep a second child for the same domain and assert that its report remains.
- Exceed the development cache cap and assert LRU eviction.
- Verify same-domain record replacement and spec-only full clearing.
- Assert that production still refuses both the watcher and the report route.
