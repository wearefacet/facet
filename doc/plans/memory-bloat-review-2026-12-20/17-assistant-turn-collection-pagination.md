# MB-17 — Paginate the assistant turn collection

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/assistant/turn.cr:343-354` selects every turn for a conversation. The query has no `LIMIT` or cursor and reads both message columns.
- `src/assistant/routes.cr:728-747` checks conversation ownership and then calls `Turn.list` for the whole collection.
- `src/assistant/routes.cr:749-752` maps every row into the response and always emits `more: false`.
- `src/assistant/routes.cr:755-760` keeps the separate latest-turn route to one row. That safeguard does not cover the collection route.

## Memory risk
A long conversation loads all stored request and response messages at once. The route then builds a second full JSON representation. The client receives no continuation signal.

## Fix plan
- Add a bounded keyset page to `Turn.list`, ordered by `idx` with a deterministic tie-breaker if needed.
- Read `limit + 1` rows. Use the extra row only to set the continuation flag.
- Return `next_cursor` and `more` from the collection route. Keep the ownership check before the query.
- Leave the latest-turn route unchanged.

## Acceptance tests
- A conversation with several pages returns bounded first and later pages.
- Cursors preserve `idx` order without duplicates or gaps.
- `more` is true only when another row exists.
- Large message payloads do not force the whole conversation into one response.
- Invalid cursors return 422. Existing ownership failures keep their status.
