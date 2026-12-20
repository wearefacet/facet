# MB-25 — Separate the SDK next-page signal from count truncation

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `packages/sdk/src/client.ts:401-423` makes `next()` depend on `res.meta.more` and then increments the page number.
- `src/http/responders.cr:666-692` defines `more` as count-cap truncation. It does not define whether another page exists.
- `src/document/list.cr:227-230` sets the service `more` flag from `total > COUNT_CAP`. `src/document/routes.cr:319-324` exposes that flag as `meta.more`.
- `packages/sdk/test/client.test.ts:347-376` tests a mocked `more: true` page. It does not test the real 150-row, 50-item case.

## Memory risk
The SDK can stop after the first page when rows remain. With 150 rows and 50 items, the backend count is below the 1000 count cap, so `more` is false and `next()` returns null after page 1. This is a correctness failure in pagination, not a count-cap signal.

## Fix plan
- Add a distinct `has_next_page` field to REST list metadata. Compute it with a one-row page probe, not from `COUNT_CAP`.
- Keep `meta.more` unchanged for count-truncation consumers.
- Make SDK `next()` follow `has_next_page`. Retain the aggregate guard.
- Version any legacy fallback so old servers do not silently regain the wrong behavior.

## Acceptance tests
- With 150 rows and 50 items, `next()` fetches pages 2 and 3, then returns null.
- A short page below the count cap still advances when the probe finds another row.
- Count-cap truncation does not by itself create or suppress a page transition.
- Aggregate count responses never advance, even when `more` is true.
- Existing explicit-page and end-of-collection tests pass with the new signal.
