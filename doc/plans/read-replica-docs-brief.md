# Brief for the documentation agent — read-replica consistency

## What was built

Reads can now be routed to a PostgreSQL read replica, with LSN-based
read-after-write consistency so a client never sees stale data after a write or
after an event that reports a change.

The feature is **config-only** (no environment variables) and **off by
default**: it activates only when a `database.cluster` entry's `replica:` URL
differs from the entry URL. A same-URL `replica:` (the test tripwire) keeps
everything inert.

## Source files (backend)

- `src/lsn.cr` — `Facet::LSN`, the WAL position token (`parse?`, `to_s`, `<=>`).
- `src/database/replica_watermark.cr` — `ReplicaWatermark`, the per-entry replay
  tracker (dedicated poll fiber, `healthy?`, `wait_for`).
- `src/database.cr` — `select_slot` / `route_read` (routing table),
  `capture_commit_lsn` (commit token after `COMMIT`).
- `src/fiber_state.cr` — per-request context (`commit_lsn`, `min_lsn`,
  `primary_required`, `require_primary!`).
- `src/http/min_lsn_handler.cr` — reads `X-Facet-Min-LSN`.
- `src/http/caching.cr` — `write_commit_lsn_header` (sets `X-Facet-LSN`).
- `src/event/publisher.cr` — stamps `headers["lsn"]` on flushed events.
- `src/config.cr` — `replica_poll_interval_ms` / `replica_max_wait_ms` /
  `replica_stale_after_ms`.
- `src/hooks/handler.cr`, `src/replication/handler.cr` — `require_primary!`.
- `src/webhook/dispatcher.cr`, `src/webhook/handler.cr` — webhook `X-Facet-LSN`.
- `src/metrics.cr` — `facet_db_read_route_total`, `facet_db_replica_wait_seconds`,
  `facet_db_replica_healthy`, `facet_db_replica_lag_bytes`.

## Source files (SDK)

- `packages/sdk/src/lsn.ts` — `parseLsn` / `formatLsn` / `observeLsn` /
  `currentMinLsn`, session `maxSeenLsn` as `bigint`.
- `packages/sdk/src/http.ts` — sends `X-Facet-Min-LSN`, records `X-Facet-LSN`.
- `packages/sdk/src/realtime.ts` — observes `headers.lsn` on frames.

## Docs already written (verify, do not rewrite from scratch)

- `doc/backend/read-replica.md` — **new**, the concern doc. Indexed in
  `doc/project-structure.md`. All four `facet_db_*` metrics are live: the
  counter and histogram have call sites; the two gauges are scrape-time views
  emitted by `HTTP::MetricsRoute.collect_gauges` via
  `Database.each_replica_watermark`.
- `doc/backend/config.md` — the three tuning keys and the "true replica only"
  rule.
- `doc/backend/webhook.md` — the `X-Facet-LSN` outbound header row + receiver
  guidance.
- `doc/packages/sdk.md` — `lsn.ts` source row and the read-replica contract row.

## Tasks for the docs agent

1. **Verify every claim** in the four docs against the source (per
   `doc/documentation.md`). Check: the routing-table reasons, the metric names,
   the config key names and defaults, the header names (`X-Facet-LSN`,
   `X-Facet-Min-LSN`), and the webhook header row.
2. **Add a public-facing page** to the docs site (`site-docs/`) if the read
   replica is a deployment-relevant feature: a short operator page on enabling
   the replica (the `replica:` sub-entry + the three keys), the consistency
   guarantee, and the client echo rule (`X-Facet-LSN` → `X-Facet-Min-LSN`).
   Write it action-first per `doc/documentation.md`; French under `fr/` per
   `doc/site-docs.md`. Run `npm run build` inside `site-docs/` as the gate.
3. **SDK README** (`packages/sdk/README.md`, ships in the npm tarball): add a
   short note that the SDK propagates the consistency token automatically and
   that callers need do nothing.
4. **Check `doc/backend/metrics.md`** lists the four new `facet_db_*` metrics
   with their labels and cardinality note.

## Do not

- Do not document planned/future work. Multi-replica support, WS-write RPC LSN,
  and a stored LSN on the `mutations` row are out of scope; they must not
  appear as "coming soon".
- Do not touch `src/`, `spec/`, or `packages/*/src/` — code and tests are
  done and green (full suite: 7960 examples, 0 failures).
