---
title: Scale reads with a replica
description: Add a PostgreSQL read replica to the config file and keep every read consistent with the latest write.
type: how-to
audience: [operator]
features: [PLT-18]
sidebar:
  order: 7
verified_at: 86d0f869
---

Your primary database carries every read and every write, and read traffic
grows faster than write traffic. Facet can send reads to a PostgreSQL read
replica and keep clients correct: a read that follows a write waits for the
replica to catch up, or falls back to the primary. The feature is off until
you name a replica in the config file — no new component, no code change.

## When to use this

- Read load keeps the primary busy and writes feel slower.
- You want heavy lists, filters, and reports off the write database.
- You already run, or plan to run, PostgreSQL streaming replication.

## Before you start

- **A PostgreSQL standby that Facet can reach.** Facet does not create the
  replica. Stand one up with the PostgreSQL tools (`pg_basebackup` plus
  streaming replication is the common path), keep it in recovery, and note
  its connection URL.
- **Two different URLs.** The feature turns on only when the `replica:` URL
  differs from the entry URL. A `replica:` that points at the same database
  stays inert — Facet reads the two values and compares them at boot.
- **A restart.** These keys bind at boot; a reload does not pick them up.

## Steps

### 1. Name the replica in the config file

Add the `replica:` sub-entry to a `database.cluster` entry. On a single
database install, one entry covers everything with the `*` resource:

```yaml
database:
  statement_timeout_ms: 5000
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        replica:
          url: !env DATABASE_REPLICA_URL
        resources: ["*"]
```

An install that already runs the cluster route table adds the same
`replica:` sub-entry to the entry whose reads you want to scale. The
sub-entry takes the same sizing fields as its parent — set
`replica.max_pool_size` when reads outnumber writes.

### 2. Restart and check the pools

Restart the backend, then ask the readiness probe:

```sh
curl -sf http://127.0.0.1:3000/Healthcheck
```

The `database.pools` array now carries two entries for `main` — the write
pool (`rw`) and the replica pool (`ro`):

```json
"pools": [
  { "database": "main", "role": "rw", "status": "ok", "error": null },
  { "database": "main", "role": "ro", "status": "ok", "error": null }
]
```

:::caution
The probe checks the replica pool like any other. A standby that stops
answering turns `/Healthcheck` degraded until it recovers, even though the
breaker keeps every read working. The `replica` array in the same body
shows the breaker state. Size your alerts accordingly.
:::

### 3. Tune the keys (optional)

The defaults fit most installs. All of them are `database:` keys, and all
of them must be positive — the boot refuses zero or a negative value.

| Key | Default | Sets |
| --- | --- | --- |
| `database.replica_poll_interval_ms` | `5` | How often Facet asks the replica how far it has replayed while it is healthy. |
| `database.replica_max_wait_ms` | `100` | How long a read waits for catch-up before it reads on the primary. |
| `database.replica_stale_after_ms` | `2000` | How long without a successful poll marks the replica unhealthy — every read goes to the primary until a poll succeeds. |
| `database.replica_trip_after` | `2` | Failed polls in a row that trip the breaker and move reads off the replica. |
| `database.replica_recover_after` | `3` | Good polls in a row, each at or under the recovery lag ceiling, that bring reads back to the replica. |
| `database.replica_trip_poll_interval_ms` | `10000` | How often Facet polls the replica while the breaker is open — a slow cadence for a replica that is already out. |
| `database.replica_trip_lag_bytes` | `30720000` | The trip lag ceiling in WAL bytes. A lag above it for `replica_trip_lag_sustained_ms` trips the breaker. |
| `database.replica_recover_lag_bytes` | `10240000` | The recovery lag ceiling in WAL bytes. A poll at or under it counts toward recovery. |
| `database.replica_trip_lag_sustained_ms` | `1000` | How long the lag must stay above the trip ceiling before the breaker opens — a brief spike does not trip it. |
| `database.replica_trip_lag_ms` | — | Deprecated alias for `replica_trip_lag_bytes`, converted at 1024 bytes per millisecond. Set one of the two. |
| `database.replica_recover_lag_ms` | — | Deprecated alias for `replica_recover_lag_bytes`, converted at 1024 bytes per millisecond. Set one of the two. |

```yaml
database:
  replica_poll_interval_ms: 5
  replica_max_wait_ms: 100
  replica_stale_after_ms: 2000
  replica_trip_after: 2
  replica_recover_after: 3
  replica_trip_lag_bytes: 30720000
  replica_recover_lag_bytes: 10240000
  replica_trip_lag_sustained_ms: 1000
```

## How it stays consistent

A replica always trails the primary a little. Facet closes that gap per
read, so a client never reads a position older than the last write it saw:

- **Writes hand out a position.** After each commit on an entry with a
  replica, the write response carries the commit position in the
  `X-Facet-LSN` header. Events, WebSocket frames, and webhook deliveries
  carry the same position.
- **Reads hand it back.** A client echoes the highest position it has seen
  as `X-Facet-Min-LSN`. Facet serves that read from the replica only when
  the replica has replayed at least that far.
- **Never stale, sometimes slower.** If the replica is behind, the read
  waits up to `replica_max_wait_ms`, then runs on the primary. The worst
  case is a slightly slower read — never old data.

<!-- d2
direction: down
read: "Read arrives with X-Facet-Min-LSN" {class: external}
caught: "Replica replayed that far?" {class: decision}
replica: "Read on the replica" {class: ok}
wait: "Wait for replay, up to the max wait"
primary: "Read on the primary" {class: info}

read -> caught
caught -> replica: "yes"
caught -> wait: "not yet"
wait -> replica: "caught up in time"
wait -> primary: "still behind"
-->
<div class="d2-diagram">
<img class="d2-diagram__img d2-diagram__light" src="/diagrams/f87f6130-light.svg" alt="Read arrives with X-Facet-Min-LSN" loading="lazy" />
<img class="d2-diagram__img d2-diagram__dark" src="/diagrams/f87f6130-dark.svg" alt="Read arrives with X-Facet-Min-LSN" loading="lazy" />
</div>

Two fallbacks run on their own, with no configuration:

- A replica that stops reporting for `replica_stale_after_ms` sends every
  read to the primary until a poll succeeds again.
- A failed checkout on the replica pool marks the replica unhealthy and
  retries the read once on the primary. The request does not fail because
  the replica is down.

## When the replica dies

A dead or lagging replica never fails a read, and it never serves stale
rows. A circuit breaker watches the polls and moves the reads off the
replica until it proves itself again:

- **Trip.** After `replica_trip_after` failed polls in a row, a lag above
  `replica_trip_lag_bytes` that persists for `replica_trip_lag_sustained_ms`,
  or one failed checkout on the replica pool, the breaker opens. A single
  high lag sample does not trip it. A failed checkout retries that read on the
  primary at once — no statement ran on the replica yet.
- **While open.** Reads run on a small read-only pool that Facet opens at
  the primary URL on the first degraded read. The primary enforces
  read-only on it, so a read can never write. The polls slow to every
  `replica_trip_poll_interval_ms`.
- **Recover.** After `replica_recover_after` good polls in a row, each with
  a lag at or under `replica_recover_lag_bytes`, the breaker closes and reads
  return to the replica. A lag between the two ceilings resets the recovery
  run without tripping the breaker.

You watch the state two ways:

```sh
curl -sf http://127.0.0.1:3000/Healthcheck | grep -o '"replica":.*'
```

The `replica` array carries one entry per configured replica:
`"ro_fallback": true` while the breaker is open, an empty array when no
replica is configured. On `/metrics`, the gauge
`facet_db_ro_fallback{database="main"}` reads `1` with the same meaning.

## Who echoes the position

- **The TypeScript SDK — nothing to do.** `@facetapp/sdk` records every
  position it sees and echoes it back on every request. See
  [The TypeScript SDK](/build/apps/data/sdk/).
- **Webhook receivers — one header.** A delivery carries the source commit
  position in `X-Facet-LSN`. When your receiver reads the changed document
  back, send that value as `X-Facet-Min-LSN` on the read. See
  [Webhook payloads](/reference/webhook-payloads/).
- **Your own clients — two headers.** Capture `X-Facet-LSN` from write
  responses, keep the highest, and send it as `X-Facet-Min-LSN` on later
  reads. A read without the header goes straight to the replica.

## Troubleshooting

**Reads never reach the replica.**

Open `/metrics` and look for `facet_db_read_route_total`. No series means
the routing never turned on: the `replica:` URL equals the entry URL, or
the entry carries no `replica:`. Fix the URL and restart.

**Reads keep falling back — `facet_db_read_route_total{reason="timeout"}` climbs.**

The replica trails the primary by more than `replica_max_wait_ms`. Check
the replication lag on the PostgreSQL side
(`pg_last_wal_replay_lsn()` against the primary position). Fix the
replication link, or raise the max wait.

**Every read lands on the primary — `facet_db_read_route_total{reason="unhealthy"}` climbs.**

The watermark poll fails, or the breaker is open: the replica is
unreachable, the credentials are wrong, or the lag sits above
`replica_recover_lag_bytes`. The gauge `facet_db_replica_healthy{database="main"}` reads
`0` while the poll fails, and the log carries a `WARN` from source
`facet.db.replica` at most every ten seconds. Fix the connection. While the
breaker is open, reads return to the replica after `replica_recover_after`
consecutive successful polls, each with lag at or under
`replica_recover_lag_ms`.

**`facet_db_ro_fallback` reads `1` for a long time.**

The breaker is open and reads run on the read-only fallback pool. Check
the standby: it is down, or its replay lag sits above
`replica_recover_lag_bytes`. The `replica_breaker_tripped` and
`replica_breaker_recovered` log lines from source `facet.db.replica`
name the reason. Bring the standby back and the gauge returns to `0`.

**`/Healthcheck` reports the `ro` pool in error.**

The standby is down or unreachable. The breaker moves reads to the
read-only fallback pool, so the app keeps working; the probe reports
degraded until the pool answers again. The `replica` array in the same
body shows `"ro_fallback": true` while the breaker is open. Bring the
standby back.

## Example

A complete `database:` section for one primary and one replica, with the
tuning keys spelled out:

```yaml
database:
  statement_timeout_ms: 5000
  replica_poll_interval_ms: 5
  replica_max_wait_ms: 100
  replica_stale_after_ms: 2000
  replica_trip_poll_interval_ms: 10000
  replica_trip_after: 2
  replica_recover_after: 3
  replica_trip_lag_bytes: 30720000
  replica_recover_lag_bytes: 10240000
  replica_trip_lag_sustained_ms: 1000
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        max_pool_size: 20
        replica:
          url: !env DATABASE_REPLICA_URL
          initial_pool_size: 0
          checkout_timeout_s: 2
          max_pool_size: 30
        resources: ["*"]
```

The replica pool opens lazily (`initial_pool_size: 0`) and carries a
short `checkout_timeout_s`. A host that is down drops packets instead of
refusing them, so a connect would otherwise wait for the operating system
timeout. Facet also sets the kernel `TCP_USER_TIMEOUT` (2 s) on every
replica connection, so an open connection to a dead host fails fast.

Both URLs ride the environment. After the restart, `/Healthcheck` lists
the `rw` and `ro` pools for `main`, and the first write response carries
an `X-Facet-LSN` header.

## Related

- [Configuration files](/admin/configure/configuration-files/) — how the
  file loads, and the cluster route table it can carry.
- [Health, metrics and logs](/admin/keep-running/monitoring/) — the probes
  and the metrics this page names.
- [Performance & sizing](/admin/install/performance/) — what one instance
  delivers, and where the limits come from.
- [Health and metrics names](/reference/health-metrics-names/) — every
  metric name, generated from the source.
- Internals on GitHub:
  [read-replica.md](https://github.com/wearefacet/facet/blob/master/doc/backend/read-replica.md) —
  the routing table and the watermark in full.
