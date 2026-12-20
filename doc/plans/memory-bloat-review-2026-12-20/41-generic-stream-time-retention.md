# MB-41 — Apply time retention before generic streams enter production

**Severity**: Low
**Status**: Latent — confirmed by static source review on 2026-12-20; only a spec caller found; no code changed.

## Evidence
- `src/event/manager.cr:138-149` lets `publish(channel)` write any named stream with MAXLEN. It applies no time-retention marker or registration.
- `src/cron/event_trim.cr:126-144` scans only the resource-stream prefix before trimming.
- `src/cron/event_lag_check.cr:44-45` defines that prefix as `FACET:RESOURCE:`.
- `spec/event/manager_spec.cr:239-250` calls generic publish for a metrics assertion. The source search found no production generic caller.

## Memory risk
- This is not a current production leak.
- A future generic channel outside the resource prefix would receive only the MAXLEN bound.
- Its entries would not receive the existing time-based trim.
- A blanket stream TTL could remove unread entries or live consumer positions.

## Fix plan
1. Require a retention decision before any production generic caller.
2. Register each generic stream with the trim pass, or place it under the managed resource prefix.
3. Reuse the existing trim-floor calculation for registered streams. Preserve every unread entry and group position.
4. Do not scan arbitrary Redis keys and do not add a blanket TTL.

## Acceptance tests
- Publish old and new entries to a registered generic channel. Confirm that only old entries are trimmed.
- Add a consumer group with unread entries. Confirm that the trim floor preserves them.
- Verify that MAXLEN still caps a burst on a generic stream.
- Confirm that an unregistered key outside the managed prefix is not scanned or deleted.
- After retention, confirm that entry and key counts match the registered retention policy.
