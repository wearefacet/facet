# MB-34 — Define notification pagination metadata

**Severity:** Low
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- The method comment defines page-size `count` and next-page `more` at `src/notifications/list.cr:56-62`.
- The code runs a capped count query at `src/notifications/list.cr:91-108`.
- The code returns that total and sets `more` from `COUNT_CAP` at `src/notifications/list.cr:144-145`.
- The documentation repeats the next-page contract at `doc/backend/notifications.md:89-93`.
- Specs assert count-cap behavior at `spec/notifications/list_spec.cr:77-113`.
- The frontend ignores `meta.more` and uses full-page length at `frontend/src/lib/notifications.svelte.ts:156-175`.

## Memory risk
- Row materialization is capped at `per_page + 1`. `per_page` clamps to 100 at `src/notifications/list.cr:36-37` and `src/notifications/list.cr:75-77`.
- This is a pagination contract issue, not an unbounded SQL row claim.
- Contract drift can stop continuation or cause an unnecessary page request.

## Fix plan
- Preserve the released `count` and `more` meanings used by code and specs.
- Use the existing probe row to add an explicit `next_page` boolean.
- Expose it as `meta.next_page` in the HTTP envelope.
- Update the method comment and backend doc to define all three fields.
- Make the frontend use `meta.next_page`. Keep its ID deduplication.

## Acceptance tests
- With five rows and `per_page = 3`, assert page 1 has `next_page = true` and page 2 has false.
- Keep the existing `count` and `more` assertions unchanged below the count cap.
- With exactly three rows, assert `next_page = false`.
- With four rows, assert page 2 continues once without duplicates.
- Above `COUNT_CAP`, assert `more` and `next_page` report their independent meanings.
- Assert the frontend stops on a full page when `next_page` is false.
