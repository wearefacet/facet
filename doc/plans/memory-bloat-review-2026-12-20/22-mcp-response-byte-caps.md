# MB-22 — Enforce MCP byte caps before materialization and on the wire

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/agent_tools/caps.cr:29-55` measures `payload.to_json` only after the caller builds the full payload. Its loop always leaves one data row.
- `src/agent_tools/caps.cr:58-68` builds the size probe with only `data` and `meta`. It omits `resolved`, although `src/agent_tools/read.cr:750-770` adds that map before applying caps.
- `src/agent_tools/discover.cr:75-131`, `src/agent_tools/history.cr:181-199`, and `src/agent_tools/artifacts.cr:172-188` return payloads without `Caps.apply_response_caps`.
- `src/mcp/routes.cr:218-242` puts the payload in both text and `structuredContent`. `src/mcp/routes.cr:290-293` serializes the final JSON-RPC body without a wire-byte check.

## Memory risk
The cap runs after the peak allocations. One oversized row can remain above the cap. The probe can undercount resolved bytes. Some tools bypass the cap entirely. MCP then duplicates the payload and adds another unbounded serialization.

## Fix plan
- Account for every response field, including `resolved`, while rows are built. Stop retention at the byte budget.
- Apply one central cap in the registry or MCP dispatch so every tool uses it. Return an explicit error when one row cannot fit.
- Add a final encoded JSON-RPC size check before `respond_json_rpc` writes the body.
- Keep fitting payloads unchanged and coordinate cursor behavior with MB-23.

## Acceptance tests
- Multi-row and single-row oversized results never exceed the configured cap.
- A resolved-heavy payload includes `resolved` in every size decision.
- Discover, backrefs, artifact-reference, and other bypass paths receive the central cap.
- The final MCP body, including text and `structuredContent`, stays within the wire budget.
- A fitting response remains byte-for-byte compatible.
