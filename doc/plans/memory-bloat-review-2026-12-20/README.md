# Memory bloat review — 2026-12-20

Status: **12 items held for user input.**

## Original review scope and method

- Review target: the current source worktree.
- Areas: Redis and Valkey key lifetimes, collection queries, file transfer, import and export, process caches, telemetry, and deployment limits.
- Method: static source review with read-only structure checks.
- Review limits at that time: no load tests, no test suites, and no runtime RSS measurements.
- Severity: 26 high, 25 medium, and 7 low issues.
- MB-41 is latent. MB-13 and MB-58 are development-only.
- MB-54 requires a recheck of the deployed Crystal runtime before transport changes.
- The original review left existing worktree changes untouched.

Each issue file keeps its original evidence, memory risk, fix plan, and acceptance tests. Line numbers refer to the reviewed worktree.

## File and import issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-02 | High | [Bound import event buffering without early publication](02-import-event-queue-growth.md) |

## Query and collection issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-15 | Medium | [Add byte budgets to REST list materialization](15-rest-response-byte-budgets.md) |
| MB-18 | Medium | [Bound assistant resume history and define replay semantics](18-assistant-resume-history-bound.md) |
| MB-24 | Low | [Validate MCP limits at configuration load](24-mcp-config-limit-validation.md) |
| MB-35 | Medium | [Bound discovery payload pages](35-app-discovery-payload-bound.md) |

## Redis and Valkey issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-36 | High | [Retire empty event streams without losing consumer positions](36-redis-stream-metadata-retention.md) |
| MB-42 | Medium | [Bound Redis key cardinality for each shared cell](42-redis-key-cardinality-bounds.md) |

## Process and deployment issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-43 | High | [Close per-call Redis clients](43-redis-client-lifetimes.md) |
| MB-44 | High | [Bound every database pool](44-database-pool-bounds.md) |
| MB-45 | High | [Reject excess global concurrent work](45-global-concurrency-bounds.md) |
| MB-49 | Medium | [Bound app discovery cache memory](49-app-discovery-cache-eviction.md) |
| MB-54 | High | [Limit WebSocket memory use](54-websocket-memory-limits.md) |

## Held decisions

| ID | Decision needed |
| --- | --- |
| MB-02 | Choose a transactional outbox or disk-spooled replay. Publication stays after commit. |
| MB-15 | Define the REST cursor wire/request format, byte-budget keys/defaults, oversized-row behavior, and compatibility. |
| MB-18 | Choose the history bound and replay semantics, including full-replay compatibility. |
| MB-24 | Approve MCP operational maxima and validation policy. |
| MB-35 | Choose payload pagination or a bounded full snapshot and check SDK compatibility. |
| MB-36 | Define safe empty-stream and group reaping before production use. |
| MB-42 | Choose cell/Redis isolation or explicit tenant quotas and assign every key-family owner. |
| MB-43 | Approve a finite Redis pool maximum for long-lived clients. Per-call client cleanup is implemented. |
| MB-44 | Approve finite database-pool defaults, including whether pool roles need different values. |
| MB-45 | Approve global HTTP/MCP active-work and waiter limits, rejection status, and WebSocket/SSE accounting. |
| MB-49 | Choose payload pagination or a bounded full snapshot and check SDK compatibility. |
| MB-54 | Recheck the deployed Crystal stdlib and inbound WebSocket buffering contract before transport changes. |

## Historical recommended implementation order

This is the original review order, not the current status.

1. **Resource guardrails:** MB-43 through MB-47.
2. **Redis lifetime and expiry safety:** MB-36 through MB-42.
3. **File and import memory:** MB-01 through MB-13.
4. **Query bounds and continuation:** MB-14 through MB-35.
5. **Resident process state:** MB-48 through MB-58.

The original review recommended focused specs for each issue, key-count and connection-count checks, and RSS checks where needed. It also recommended `make test` and `bin/ameba` after implementation.
