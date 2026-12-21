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
  replica_poll_interval_ms: 5          # watermark poll cadence (healthy)
  replica_max_wait_ms: 100             # longest a read waits before falling back
  replica_stale_after_ms: 2000         # no poll for this long → replica unhealthy
  replica_trip_poll_interval_ms: 10000 # poll cadence while the breaker is open
  replica_trip_after: 2                # failed polls in a row that trip the breaker
  replica_recover_after: 3             # healthy polls in a row that recover it
  replica_trip_lag_bytes: 30720000     # lag above this starts the trip timer
  replica_recover_lag_bytes: 10240000  # at or under this counts toward recovery
  replica_trip_lag_sustained_ms: 1000  # the lag must stay above the trip ceiling this long
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        replica:
          url: !env DATABASE_REPLICA_URL
          initial_pool_size: 0         # open lazily, so a dead host does not refuse boot
          checkout_timeout_s: 2        # bound a checkout to a dead node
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
| 4 | the watermark is unhealthy (breaker open, or no fresh poll) | rw | `unhealthy` |
| 5 | the request carries no min LSN | ro | `no_min_lsn` |
| 6 | the replica caught up within `replica_max_wait_ms` | ro | `caught_up` |
| 7 | the wait timed out | rw | `timeout` |

A `ro` decision checks a connection out of the replica pool. An `rw`
decision picks its pool by reason: `unhealthy` uses the **read-only
fallback pool** described below; `timeout` and an `ro_error` checkout
retry land on the entry's write pool — the primary answers its polls, only
that one read could not come from the replica. The trip that the `ro_error`
retry records sends the next reads to the fallback until the breaker
recovers.

`Database.with_resource_connection` applies the entry-and-mode reuse rule before a new pool checkout. A reused pin does not make a new routing decision. A same-entry `rw` pin can serve an `ro` request on the primary. A same-entry `ro` pin also stays in use. All other cases use an independent connection. A fresh independent read-only checkout follows the normal `select_slot` and replica rules. It also uses the normal checkout recovery: a replica error or a full fallback pool retries the read on the primary. Recovery does not take a write-limiter slot or replace the outer fiber pins. Independent read-write checkouts keep their direct primary side-write contract and take no write-limiter slot. See [`config.md`](config.md) → The `database.cluster` route table.

## Circuit breaker — reads fall back to the primary

When the replica dies (a node loss, a failover in progress), reads must keep
working. A per-entry **circuit breaker** on the watermark moves them off the
replica and back:

- **Trip.** After `replica_trip_after` failed polls in a row (connect error
  or timeout), or when a successful poll measures a lag above
  `replica_trip_lag_bytes` for at least `replica_trip_lag_sustained_ms`.
  A single lag sample does not trip it, so a brief replication spike does
  not move reads. A replica catching up after a rebuild serves stale data
  to reads without a min LSN — as bad as an unreachable one.
- **Recover.** After `replica_recover_after` successful polls in a row, each
  with a lag at or under `replica_recover_lag_bytes`. A lag between the
  recover and trip ceilings resets the recovery run without tripping. The
  gap between the two ceilings, the sustain window, and several polls on
  each side keep the breaker from flapping.
- **Cadence.** The watermark polls every `replica_poll_interval_ms` while
  healthy and every `replica_trip_poll_interval_ms` while tripped.
- **A request trips it too.** When a checkout from the replica pool fails
  with a connection-level error (the host is gone), the request trips the
  breaker at once (no statement ran yet) and retries that read on the
  primary — reason `ro_error`. A `DB::PoolTimeout` is not a dead replica but
  a healthy pool at its concurrency limit: on the replica pool it re-raises
  without tripping, and on the fallback pool it overflows the read to the
  primary without tripping (the fallback pool is small, so a busy one must
  not fail reads). The next read picks the fallback until the breaker
  recovers.

The polls measure lag in WAL bytes (the `facet_db_replica_lag_bytes`
gauge), and the lag ceilings are in WAL bytes. The deprecated
`replica_trip_lag_ms` and `replica_recover_lag_ms` keys still load,
converted at 1024 bytes per millisecond — about 1 MiB of replay per
second. Set each ceiling once: setting both the byte key and its `_ms`
alias fails the config load.

While tripped, a read routes to the **fallback pool**: the primary URL with
read-only enforcement (`SET default_transaction_read_only = on`), kept small
(one initial connection, max two). It opens lazily on first use, so a
deployment that never loses its replica holds no read connection to the
primary. A read that asked for the replica never writes because it landed on
the primary.

**Dead nodes hang, they do not refuse.** A server that went down drops
packets, so a connect waits for the OS timeout. The replica pool therefore
carries a short `checkout_timeout_s`, opens no connection up front
(`initial_pool_size: 0`), and sets the kernel `TCP_USER_TIMEOUT` on every
replica connection (`tcp_user_timeout`, 2 s) so an already-open connection
fails fast. On a trip, the watermark closes the replica pool's idle
connections — they point at a dead or demoted host; the pool reopens them on
demand when the replica recovers.

## Server-side consumers always read the primary

A server-side consumer that reads in order to write must not read a lagging
replica: a stale read there writes the stale value into a document. The
replication handler and the hooks handler call
`Fiber.current.require_primary!` at their entry points. They already pin the
`rw` pool; the flag is a belt-and-braces guard.

## SDK

`@facetapp/sdk` keeps the highest LSN seen by each client (`LsnTracker`), from
`X-Facet-LSN` headers and WebSocket frame `headers.lsn`, and sends
`X-Facet-Min-LSN` on every request. The tracker is per client, so a
server-side SDK serving several users never shares one watermark. See
[`../packages/sdk.md`](../packages/sdk.md).

## Web app

The SvelteKit app does not use the SDK; it keeps the same watermark in
`frontend/src/lib/lsn.ts`. `apiFetch` adds `X-Facet-Min-LSN` when the tab has
seen a position and records the `X-Facet-LSN` of every response, and the
WebSocket client records `headers.lsn` on each frame. The state is
module-level and per tab; every read and write is guarded on `typeof window`,
so SSR never touches it. Without this the app would read a stale replica
after a save (routing rule 5, `no_min_lsn`).

## Webhook receivers

A webhook fires immediately after commit, before the replica may have
caught up. Its body's `content` is only the `{id}` frame, so a receiver
reads the document back — and that read is exposed to replica lag unless it
carries a position. The webhook therefore sends the source commit position
as the `X-Facet-LSN` header (from the event's `lsn`). A receiver echoes it
back as `X-Facet-Min-LSN` on its callback read, so the read waits for, or
bypasses, a lagging replica. See [`webhook.md`](webhook.md) → Execute path.

## Metrics

Emitted only when at least one replica is configured (a same-URL `replica:`
never routes, so it never emits):

| Metric | Kind | Meaning |
|---|---|---|
| `facet_db_read_route_total{target,reason}` | counter | One per read routing decision. `target` is `ro` or `rw`; `reason` is the routing-table reason above, plus `ro_error` for the checkout-failure retry |
| `facet_db_replica_wait_seconds` | histogram | Seconds a read waited for the replica (one observation per `wait_for` call) |
| `facet_db_replica_healthy{database}` | gauge | `1` when the breaker is closed and the last watermark poll is fresh, else `0` |
| `facet_db_replica_lag_bytes{database}` | gauge | Primary WAL position minus replica replay position, in bytes, at the last poll |
| `facet_db_ro_fallback{database}` | gauge | `1` while the breaker is open — reads are served from the fallback pool |

The gauges are scrape-time views: `HTTP::MetricsRoute.collect_gauges` reads `Database.each_replica_watermark` and labels each series by the database entry name. The lag gauge samples the primary's `pg_current_wal_lsn()` once per watermark poll interval on a dedicated single-connection primary pool; a replica that is a promoted primary reports `0`.

See [`metrics.md`](metrics.md) for the labels and the cardinality policy.
