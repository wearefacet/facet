# MB-19 — Budget reference expansion before resolution

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/agent_tools/read.cr:172-185` expands references for every listed row. `src/agent_tools/read.cr:226-244` also expands a single document.
- `src/agent_tools/read.cr:479-501` collects reference URNs from each row. `src/agent_tools/read.cr:529-550` flattens and deduplicates all of them before calling `Document::Resolve`.
- `src/document/resolve.cr:90-150` fetches every matching full projection with `query_all`. It has no row or byte budget.
- The direct `resolve_refs` input cap is at `src/agent_tools/read.cr:269-279`. The cited `src/doctype/field_types/reference_type.cr:135-176` validates collection values; it does not contain that cap.

## Memory risk
Expansion multiplies page rows by their references. It retains all URNs and all resolved content before response caps run. The direct input cap does not protect the expand path.

## Fix plan
- Add reference-count and resolved-byte budgets while `resolved_map` collects URNs. Stop before an unbounded resolve call.
- Fetch resolved projections in bounded batches. Include their encoded size in the expansion budget.
- Return an explicit cap error or continuation signal. Never return a silent partial `resolved` map.
- Preserve RBAC masking and the existing non-disclosure rules.

## Acceptance tests
- A page with many collection references hits the expansion budget before a batch fetch.
- Large resolved documents cannot exceed the resolved-byte budget.
- A partial expansion always carries an explicit truncation or error signal.
- Direct `resolve_refs` still rejects input above `max_result_rows`.
- Denied, tombstoned, and unknown targets remain absent. Field masks remain applied.
