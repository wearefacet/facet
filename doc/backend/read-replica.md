# Read replica — LSN-based read-after-write consistency

Routes read traffic to a PostgreSQL read replica without ever showing a
client stale data after a write, or after an event that reports a change.

## Source files

- `src/lsn.cr` — `Facet::LSN`, the WAL position token.
- `src/database/replica_watermark.cr` — `ReplicaWatermark`, the per-entry
  replay tracker.
- `src/database.cr` — `select_slot` / `route_read` (the routing table),
  `capture_commit_lsn` (the commit token).
- `src/fiber_state.cr` — the per-request consistency context.
- `src/http/min_lsn_handler.cr` — the `X-Facet-Min-LSN` reader.
- `src/http/caching.cr` — `write_commit_lsn_header` (the `X-Facet-LSN` writer).
- `src/event/publisher.cr` — the `lsn` event header.

## The problem

A mutation commits on the primary, an event reaches a consumer or a browser,
and that consumer reads — from the replica, which has not replayed the commit
yet. The read shows old data.

## The mechanism

Every write returns the WAL position (LSN) of its commit. Every event carries
it. A read that carries an LSN runs on the replica only once the replica has
replayed at least that far; otherwise it waits briefly, then falls back to the
primary.

- **Commit token.** After the outermost `COMMIT` of a transaction that
  recorded at least one mutation on an entry with a read replica,
  `Database.capture_commit_lsn` runs `SELECT pg_current_wal_lsn()` on the same
  primary connection. The value is cluster-wide and read after `COMMIT`
  returns, so it is exact and safe behind PgBouncer. It lands on
  `Fiber#commit_lsn`.
- **Response header.** `X-Facet-LSN: <X/Y>` on write responses
  (`Caching.write_commit_lsn_header`).
- **Event header.** `headers["lsn"]` on every flushed event
  (`Event::Publisher`).
- **Request header.** The client echoes the highest LSN it has seen back as
  `X-Facet-Min-LSN`; `MinLSNHandler` stores it on `Fiber#min_lsn`.
- **Watermark.** `ReplicaWatermark` polls `pg_is_in_recovery(),
  pg_last_wal_replay_lsn()` on a dedicated single-connection pool and records
  the replay position. `wait_for(min, timeout)` blocks until the replica
  reaches `min` or the timeout elapses.

## Enabling it

The replica is the `replica:` sub-entry of a `database.cluster` entry (see
[`config.md`](config.md) → The `database.cluster` route table). The feature
is **enabled only when the replica URL differs from the entry URL**. A
same-URL `replica:` — the test suite's read-only tripwire — keeps every read
on the enforced primary pool and captures no LSN: the routing and the
watermark stay inert.

```yaml
database:
  replica_poll_interval_ms: 5      # watermark poll cadence
  replica_max_wait_ms: 100         # longest a read waits before falling back
  replica_stale_after_ms: 2000     # no poll for this long → replica unhealthy
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        replica:
          url: !env DATABASE_REPLICA_URL
        resources: ["*"]
```

## Routing table

`Database.route_read` decides where one read on an entry goes. The reason
label feeds `facet_db_read_route_total`.

| # | Condition | Target | Reason |
|---|---|---|---|
| 1 | entry has no watermark (feature off / same-URL tripwire) | rw | `no_replica` |
| 2 | the fiber already holds a read-write connection | rw | `in_tx` |
| 3 | the request called `require_primary!` | rw | `primary_required` |
| 4 | the watermark is unhealthy | rw | `unhealthy` |
| 5 | the request carries no min LSN | ro | `no_min_lsn` |
| 6 | the replica caught up within `replica_max_wait_ms` | ro | `caught_up` |
| 7 | the wait timed out | rw | `timeout` |

If an ro checkout fails (replica down, failover), the replica is marked
unhealthy and the read retries once on the primary — reason `ro_error`.

## Server-side consumers always read the primary

A server-side consumer that reads in order to write must not read a lagging
replica: a stale read there writes the stale value into a document. The
replication handler and the hooks handler call
`Fiber.current.require_primary!` at their entry points. They already pin the
`rw` pool; the flag is a belt-and-braces guard.

## SDK

`@facetapp/sdk` keeps the highest LSN seen this session (`observeLsn`), from
`X-Facet-LSN` headers and WebSocket frame `headers.lsn`, and sends
`X-Facet-Min-LSN` on every request. See
[`../packages/sdk.md`](../packages/sdk.md).

## Webhook receivers

A webhook fires immediately after commit, before the replica may have
caught up. Its body's `content` is only the `{id}` frame, so a receiver
reads the document back — and that read is exposed to replica lag unless it
carries a position. The webhook therefore sends the source commit position
as the `X-Facet-LSN` header (from the event's `lsn`). A receiver echoes it
back as `X-Facet-Min-LSN` on its callback read, so the read waits for, or
bypasses, a lagging replica. See [`webhook.md`](webhook.md) → Execute path.

## Metrics

Emitted only when at least one replica is configured:

| Metric | Kind | Meaning |
|---|---|---|
| `facet_db_read_route_total{target,reason}` | counter | One per read routing decision |
| `facet_db_replica_wait_seconds` | histogram | Seconds a read waited for the replica |
| `facet_db_replica_healthy` | gauge | 1 when the last poll is fresh |
| `facet_db_replica_lag_bytes` | gauge | Primary LSN minus replica replay LSN |

## Scope

v1 assumes exactly one replica behind the `replica:` URL. Several replicas
behind one service are a follow-up: the poller and the read could hit
different replicas.
