# Memory bloat review — 2026-12-20

Status: **draft — awaiting review.** This folder contains 58 issue plans. No implementation has started.

## Scope and method

- Review target: the current source worktree.
- Areas: Redis and Valkey key lifetimes, collection queries, file transfer, import and export, process caches, telemetry, and deployment limits.
- Method: static source review with read-only structure checks.
- Limits: no load tests, no test suites, and no runtime RSS measurements.
- Severity: 26 high, 25 medium, and 7 low issues.
- MB-41 is latent. MB-13 and MB-58 are development-only.
- MB-54 requires a recheck of the deployed Crystal runtime before transport changes.
- Existing worktree changes were left untouched.

Each issue file records evidence, memory risk, a fix plan, and acceptance tests. Line numbers refer to the reviewed worktree.

## File and import issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-01 | High | [Stream document import staging before row validation](01-document-import-buffering.md) |
| MB-02 | High | [Bound import event buffering without early publication](02-import-event-queue-growth.md) |
| MB-03 | High | [Cap portable archive expansion and metadata reads](03-portable-archive-expansion-limits.md) |
| MB-04 | High | [Stream package contents instead of retaining the envelope](04-package-archive-memory-retention.md) |
| MB-05 | High | [Stream registry downloads to bounded temporary files](05-registry-download-buffering.md) |
| MB-06 | High | [Stream non-bulk portable document paths](06-portable-document-materialization.md) |
| MB-07 | Medium | [Add byte limits to portable document entries](07-portable-document-entry-byte-limits.md) |
| MB-08 | Medium | [Close portable import resources on every exit](08-portable-import-resource-cleanup.md) |
| MB-09 | Medium | [Move bulk duplicate tracking out of the Crystal heap](09-bulk-duplicate-tracking-growth.md) |
| MB-10 | Medium | [Add byte budgets to export and bulk-import batches](10-export-batch-byte-budgets.md) |
| MB-11 | Medium | [Stream artifact metadata queries and stop at the first match](11-artifact-metadata-query-bounds.md) |
| MB-12 | Low | [Paginate artifact prune and reconcile maintenance](12-artifact-maintenance-set-materialization.md) |
| MB-13 | Low | [Stream development watcher fingerprint reads](13-dev-watcher-whole-file-reads.md) |

## Query and collection issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-14 | High | [Enforce the document list page cap in the service](14-document-list-service-page-cap.md) |
| MB-15 | Medium | [Add byte budgets to REST list materialization](15-rest-response-byte-budgets.md) |
| MB-16 | High | [Remove the audit child-ID prefetch](16-audit-child-id-prefetch.md) |
| MB-17 | High | [Paginate the assistant turn collection](17-assistant-turn-collection-pagination.md) |
| MB-18 | Medium | [Bound assistant resume history and define replay semantics](18-assistant-resume-history-bound.md) |
| MB-19 | High | [Budget reference expansion before resolution](19-reference-expansion-budget.md) |
| MB-20 | Medium | [Paginate agent metadata collections](20-agent-metadata-collection-pagination.md) |
| MB-21 | Medium | [Batch search doctype enumeration](21-search-doctype-enumeration.md) |
| MB-22 | High | [Enforce MCP byte caps before materialization and on the wire](22-mcp-response-byte-caps.md) |
| MB-23 | High | [Make MCP truncation cursors resume at the first omitted row](23-mcp-truncation-cursor.md) |
| MB-24 | Low | [Validate MCP limits at configuration load](24-mcp-config-limit-validation.md) |
| MB-25 | Medium | [Separate the SDK next-page signal from count truncation](25-sdk-next-page-signal.md) |
| MB-26 | Medium | [Page REST sidecar lists](26-rest-sidecar-pagination.md) |
| MB-27 | Medium | [Add cursors to backrefs fan-out](27-backrefs-pagination.md) |
| MB-28 | Medium | [Paginate capped search results](28-search-result-pagination.md) |
| MB-29 | Medium | [Continue agent artifact references](29-artifact-reference-pagination.md) |
| MB-30 | Medium | [Paginate artifact admin sub-lists](30-artifact-admin-sublist-pagination.md) |
| MB-31 | Medium | [Bound digest backlog claims](31-notification-digest-backlog.md) |
| MB-32 | Medium | [Batch notification account fan-out](32-notification-account-fanout.md) |
| MB-33 | Low | [Scope running ID reads to the page](33-running-conversation-id-scan.md) |
| MB-34 | Low | [Define notification pagination metadata](34-notification-pagination-contract.md) |
| MB-35 | Medium | [Bound discovery payload pages](35-app-discovery-payload-bound.md) |

## Redis and Valkey issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-36 | High | [Retire empty event streams without losing consumer positions](36-redis-stream-metadata-retention.md) |
| MB-37 | High | [Remove stale IDs from Redis secondary index sets](37-redis-secondary-index-sets.md) |
| MB-38 | High | [Prevent device polls from recreating expired hashes](38-oauth-device-poll-expiry-race.md) |
| MB-39 | High | [Make Redis writes and TTL assignment atomic per key](39-redis-non-atomic-ttl-writes.md) |
| MB-40 | Medium | [Evict active-account metrics state without a scrape](40-active-account-metrics-state.md) |
| MB-41 | Low, latent | [Apply time retention before generic streams enter production](41-generic-stream-time-retention.md) |
| MB-42 | Medium | [Bound Redis key cardinality for each shared cell](42-redis-key-cardinality-bounds.md) |

## Process and deployment issues

| ID | Severity | Plan |
| --- | --- | --- |
| MB-43 | High | [Close per-call Redis clients](43-redis-client-lifetimes.md) |
| MB-44 | High | [Bound every database pool](44-database-pool-bounds.md) |
| MB-45 | High | [Reject excess global concurrent work](45-global-concurrency-bounds.md) |
| MB-46 | High | [Cap the production heap by default](46-production-heap-cap-default.md) |
| MB-47 | High | [Apply heap caps from explicit config files](47-explicit-config-heap-cap.md) |
| MB-48 | High | [Evict stale negative-cache entries](48-negative-cache-eviction.md) |
| MB-49 | Medium | [Bound app discovery cache memory](49-app-discovery-cache-eviction.md) |
| MB-50 | Medium | [Evict OIDC discovery cache entries](50-oidc-discovery-cache-eviction.md) |
| MB-51 | Medium | [Bound the template compile cache](51-template-compile-cache-eviction.md) |
| MB-52 | Medium | [Remove idle MCP session semaphores](52-mcp-session-map-eviction.md) |
| MB-53 | High | [Bound metrics label cardinality](53-metrics-label-cardinality.md) |
| MB-54 | High | [Limit WebSocket memory use](54-websocket-memory-limits.md) |
| MB-55 | High | [End WebSocket root traces at upgrade](55-websocket-trace-retention.md) |
| MB-56 | High | [Bound the OTLP exporter queue](56-otlp-exporter-queue-bound.md) |
| MB-57 | Medium | [Remove stale event subscribers](57-event-subscriber-removal.md) |
| MB-58 | Low | [Evict development check reports](58-dev-check-report-cache.md) |

## Open design decisions

1. **Import events — MB-02.** Choose a transactional outbox or disk-spooled replay. Redis publication must stay after commit. Preserve the existing at-most-once loss accounting.
2. **Assistant replay — MB-18.** Choose the history bound and the replay semantics. Full byte-identical replay conflicts with a hard memory ceiling.
3. **Stream retirement — MB-36 and MB-41.** Define safe empty-stream and group reaping. Do not use a blanket TTL on active streams.
4. **Shared-cell isolation — MB-42.** Choose Redis isolation per cell or explicit tenant quotas. Assign an owner to every key family first.
5. **Collection exceptions — MB-26 through MB-30.** The default rule is that every collection has continuation. Record any approved exception explicitly.
6. **Discovery contract — MB-35 and MB-49.** Choose payload pagination or a bounded full snapshot. Check SDK compatibility before changing the response shape.
7. **WebSocket transport — MB-54.** Recheck the deployed Crystal stdlib. Enforce the inbound byte limit before full message buffering.

## Recommended implementation order

1. **Resource guardrails:** MB-43 through MB-47.
2. **Redis lifetime and expiry safety:** MB-36 through MB-42.
3. **File and import memory:** MB-01 through MB-13.
4. **Query bounds and continuation:** MB-14 through MB-35.
5. **Resident process state:** MB-48 through MB-58.

Run the focused specs for each issue during implementation. Add key-count, connection-count, and RSS checks where the issue needs them. Run `make test` and `bin/ameba` after the implementation is complete.
