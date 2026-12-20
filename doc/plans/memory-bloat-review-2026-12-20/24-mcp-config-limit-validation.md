# MB-24 — Validate MCP limits at configuration load

**Severity:** Low
**Status:** Held for user input; no implementation remains for this item. Any partial work was reverted.

**Held decision:** Approve MCP operational maxima and validation policy.

## Evidence
- `src/config.cr:740-749` builds `MCPConfig` directly from four `read_int` values. `src/config.cr:313-317` defines no positivity or upper-bound checks on the record.
- `src/agent_tools/read.cr:649-655` clamps requested items to `max_result_rows`. A non-positive or very large configured cap reaches this calculation.
- `src/mcp/dispatch.cr:107-128` uses `max_concurrency_per_sid` as the channel capacity and fills it with `cap.times`.
- `src/document/list.cr:770-800` caps the count window at `COUNT_CAP + 1`. `src/agent_tools/read.cr:172-185` derives `has_more` by comparing that capped total with `items`.

## Memory risk
Invalid limits can defeat the intended memory safeguards. A non-positive concurrency value can break semaphore setup or waiting. A large row or byte limit permits large allocations. A row limit above the count cap can make `has_more` false while more rows exist.

## Fix plan
- Validate every MCP limit during config loading. Require positive values and documented upper bounds.
- Reject invalid configuration before any listener or semaphore starts.
- Keep `max_result_rows` at or below the list count-cap contract, or replace the comparison with a real page probe.
- Add the same validation to runtime settings writes if those writes can change MCP values.

## Acceptance tests
- Zero, negative, and above-maximum values fail loading for each MCP limit.
- Valid boundary values load and preserve the documented defaults when keys are absent.
- Semaphore creation never receives a non-positive capacity.
- A page above the count cap still reports the correct next-page state.
- Invalid runtime updates are rejected without changing the active config.
