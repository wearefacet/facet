# MB-27 — Add cursors to backrefs fan-out

**Severity:** Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- REST accepts only the `items` cap and returns `items` plus `capped` at `src/document/routes.cr:513-540`.
- `Backrefs.call` has a limit but no page or cursor at `src/document/backrefs.cr:70-96`.
- The fan-out enumerates every readable doctype at `src/document/backrefs.cr:88-94`.
- `referring_doctypes` uses unbounded `query_all` at `src/document/backrefs.cr:112-122`.
- Each row query uses the remaining limit at `src/document/backrefs.cr:134-168`.
- The agent and SDK expose no continuation parameter at `src/agent_tools/history.cr:181-198` and `packages/sdk/src/client.ts:139-143`.

## Memory risk
- Row materialization is capped by `limit` and by the remaining per-doctype limit.
- The strict pagination defect prevents access to rows beyond that cap.
- Separate metadata work is unbounded. The pair query and readable-doctype enumeration can grow with the schema.

## Fix plan
- Define a keyset cursor for `(domain, doctype, src_id)` in the existing group order.
- Read referring pairs in keyset batches. Read rows with a `limit + 1` probe.
- Return `next_cursor` when the probe finds another readable row.
- Drive fan-out from bounded referring pairs instead of the full readable-doctype list.
- Preserve target gates, row scopes, and `references_only` filtering.
- Expose the cursor through REST, the agent tool, and `BackrefsParams` in the SDK.

## Acceptance tests
- Create `limit + 1` backrefs in one doctype. Assert a second page returns the remainder.
- Repeat across a doctype boundary. Assert stable order and no duplicates.
- Assert an exact-cap result has no next cursor.
- Assert unreadable referrers stay hidden and `references_only` keeps its meaning.
- Assert agent and SDK cursor round trips return the same continuation.
