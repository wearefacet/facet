# MB-36 — Retire empty event streams without losing consumer positions

**Severity:** High
**Status**: Held for user input; no implementation remains for this item.

**Held decision:** Define safe empty-stream and group reaping before production use.

## Evidence
- `src/event/subscriber/stream.cr:308-319` creates groups with `mkstream: true`. This can create a stream key before any entry exists.
- `src/event/manager.cr:120-121` applies MAXLEN to resource entries. `src/cron/event_trim.cr:118-144` applies the time trim. Neither path deletes an empty stream key.
- `src/cron/event_group_reconcile.cr:132-163` destroys only stale groups that pass the liveness check.
- `src/cron/event_group_reconcile.cr:181-201` keeps a group when its consumer list is empty or unreadable. Group metadata can therefore keep an empty stream key alive.

## Memory risk
- Subscription and doctype churn can leave empty keys and stale group metadata.
- MAXLEN and time trimming bound entries, not stream-key count.
- A blanket TTL can remove unread entries or a live group position.

## Fix plan
1. Add an explicit group-retirement call to subscription removal. The owning manager must confirm that the subscription ended.
2. Check for no consumers and no unread entries before retirement. Preserve every other group and its last-delivered position.
3. Keep the current conservative cron behavior for unknown groups. An empty consumer list alone must not prove abandonment.
4. After group processing, run one Lua script per stream. Recheck zero entries and zero groups, then delete the key.
5. Do not set a blanket TTL on an active stream.

## Acceptance tests
- Create a stream with `mkstream` and no entries. Confirm that cleanup removes it only when it has no groups.
- Keep an empty stream with an unretired group. Confirm that its position and metadata survive cleanup.
- Add unread entries and an active consumer. Confirm that neither trim nor cleanup deletes them.
- Race cleanup with XADD and XGROUP CREATE. Confirm that the atomic recheck preserves the new state.
- Repeat subscription creation and removal. Confirm that the stream-key count returns to its baseline.
