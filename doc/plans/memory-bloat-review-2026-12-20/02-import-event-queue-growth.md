# MB-02 — Bound import event buffering without early publication

**Severity:** High
**Status:** Held for user input; no implementation remains for this item.

**Held decision:** Choose a transactional outbox or disk-spooled replay. Publication stays after commit.

## Evidence
- `src/event/publisher.cr:95-122` appends one fiber-local `PendingEvent` for every enqueue call.
- `src/event/publisher.cr:134-148` publishes the pending array in one flush and then clears the fiber queue.
- `src/import_export/import.cr:131-163` applies every row inside one database transaction.
- `src/import_export/import.cr:165-176` discards buffered events after rollback.
- `src/import_export/import.cr:179-187` flushes only after the commit lands.

## Memory risk
- A large import retains one event object and its payload for each changed row.
- Heap growth lasts until the single post-commit flush finishes.
- The flush can also create a large burst of publisher work.

## Fix plan
1. Preserve the rule that Redis publication happens only after commit.
2. Replace the fiber-local array with a disk-spooled pending-event replay log.
3. Evaluate a transactional outbox written with each mutation as the alternative.
   Compare replay atomicity, cleanup, and existing loss accounting before selection.
4. Replay committed events in bounded batches. Discard spooled events on rollback.
5. Do not move the Redis flush into the row transaction.

## Acceptance tests
- No event reaches Redis before the import transaction commits.
- A rollback publishes no event from any row in the import.
- A large import does not retain one pending event per row in the Crystal heap.
- Committed events retain their order, payload, and mutation identifiers.
- Flush failures keep the existing at-most-once loss accounting.
- Nested and reentrant event behavior remains unchanged.
