# MB-29 — Continue agent artifact references

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `Artifact::Refs.call` stops at `limit` and returns only `items` and `capped` at `src/artifact/refs.cr:60-90`.
- Each pair query uses the remaining limit at `src/artifact/refs.cr:128-170`.
- The agent passes `mcp.max_result_rows` and returns no cursor at `src/agent_tools/artifacts.cr:172-188`.
- `reference_pairs` separately uses unbounded `query_all` at `src/artifact/refs.cr:98-120`.

## Memory risk
- Agent row materialization is capped by `mcp.max_result_rows`.
- The defect is failure of the strict pagination requirement. Later references are unreachable.
- Pair metadata is separately unbounded. Cross-link `MB-11` owns that cross-link enumeration fix.

## Fix plan
- Add a keyset cursor for the existing pair order and `last_reference_at DESC, id ASC` row order.
- Fetch `limit + 1` readable rows. Return `next_cursor` in the service result.
- Accept and return the cursor in the agent tool contract.
- Coordinate the bounded pair scan with `MB-11`. Do not add a second pair-enumeration design here.
- Preserve the artifact gate and per-doctype read scopes.

## Acceptance tests
- Create `cap + 1` readable references in one pair. Assert page 2 returns the remainder.
- Repeat across a pair boundary. Assert no duplicates or omissions.
- Assert an exact-cap result has no next cursor.
- Assert denied referrers remain hidden and artifact denials keep their current status.
- Assert the agent cursor round trip preserves field and timestamp data.
