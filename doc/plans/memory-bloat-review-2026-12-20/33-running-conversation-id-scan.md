# MB-33 — Scope running ID reads to the page

**Severity:** Low
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- The conversation route computes a bounded page offset and loads one page at `src/assistant/routes.cr:239-250`.
- The same request loads a separate global active-ID set at `src/assistant/routes.cr:252-264`.
- `running_conversation_ids` selects every distinct running conversation ID at `src/assistant/turn.cr:264-273`.
- That query has no account or page-ID predicate at `src/assistant/turn.cr:268-272`.

## Memory risk
- The conversation page cap does not bound the active-ID set.
- Every list request can hold running IDs for all accounts.
- The set grows with the running population, not with the requested page size.

## Fix plan
- Pass the current page's conversation IDs into `running_conversation_ids`.
- Add `conversation_id = ANY($1)` to the running-turn query.
- Return an empty set without a query when the page has no rows.
- Keep one batch query for the page. Do not replace it with per-row probes.
- Keep the existing owner scope on the conversation page query.

## Acceptance tests
- Create running conversations for two accounts. Assert each list shows only its own active flags.
- Create `page_size + 1` conversations. Assert both pages keep correct active flags.
- Assert the running-ID query receives at most the current page's IDs.
- Assert an empty page returns an empty active set without a running-turn query.
- Assert a conversation outside the supplied ID set never enters the result set.
