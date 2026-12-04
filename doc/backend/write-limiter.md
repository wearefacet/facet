# Write limiter

Per-instance write limiter that stops a single Facet instance from saturating the shared PostgreSQL write capacity of a cell. Throttling happens when a read-write request checks out a connection; the real cost is settled at commit.

## Source files

- `src/write_limiter.cr` — `Facet::WriteClass`, `Facet::WriteThrottled`, `Facet::WriteLimiter` (the GCRA `Bucket`, the `CountingSemaphore`, the `Config`, and the process singleton)
- `src/database.cr` — the checkout wrapper (`acquire_write_slot` in `with_pinned`) and the commit settle (`settle_write_limiter` in `leave_transaction`)
- `src/mutation/client.cr` — `insert_mutation` counts each mutation against the transaction
- `src/fiber_state.cr` — `write_class`, `mutation_count`, `current_rw?` on `Fiber`
- `src/http/json_error_handler.cr` — maps `WriteThrottled` to HTTP 429
- `src/metrics.cr` — the `facet_write_*` series

## Default: disabled

Every limit defaults to `0` — not enforced. A disabled config installs no bucket and no semaphore (`Facet::WriteLimiter.enabled?` is false); the checkout wrapper short-circuits and the disabled path allocates, locks and sleeps nothing. With the default config, behaviour and performance are identical to a limiter-free build.

## Request classes

Each fiber carries a `WriteClass` (default `Interactive`):

| Class | Surfaces | Throttling |
| --- | --- | --- |
| `interactive` | UI/user requests | Entry fee; refused with `WriteThrottled` when the wait exceeds `max_wait` |
| `bulk` | imports, batch API endpoints, assistant batch edits, background jobs | Entry fee; sleeps and paces itself, no upper bound |
| `system` | migrations, compaction, retention sweeps, admin repair | Never throttled, never counted against the concurrency cap |

Bulk surfaces set the class on their entry fiber: `Jobs::Worker#spawn_process` (every background job), `AgentTools::Write.batch` (assistant/MCP batch). System tasks set it in `Cron::Scheduler#spawn_fire` (every scheduled task). All other paths keep the `Interactive` default.

## Model

Two GCRA rate limiters, one per throttled class, plus one concurrency semaphore.

- **Entry fee.** At a fresh read-write checkout — a read-write request; a read routed to the primary (a `timeout` or `primary_required` read) takes no fee — `reserve(1)` admits or reports the wait. The bucket's state is the theoretical arrival time (`@tat`) in monotonic seconds; the tolerance is `(burst - 1) * interval`, so exactly `burst` tokens fit at once.
- **Settle.** At the outermost `COMMIT`, `mutation_count - 1` extra tokens are charged without blocking — the bucket may go into debt, which delays the *next* checkout. A rollback charges nothing extra.
- **Concurrency cap.** A semaphore bounds read-write transactions in flight. It applies to `interactive` + `bulk`, not `system`.

The hard rule: no sleeping or waiting ever holds a connection, a semaphore slot or an open transaction. All waits happen in `acquire_write_slot`, before `slot.pool.checkout`; the semaphore is released in `with_pinned`'s `ensure`.

Re-entrancy: a nested checkout on a fiber that already holds `db_rw` returns the pin immediately (`with_pinned`), so it pays no second fee and takes no second semaphore slot — a cap of 1 cannot deadlock.

## Configuration

The `write_limiter:` YAML section. Each key may be a plain scalar or an `!env?` link to the matching `FACET_WRITE_*` variable:

```yaml
write_limiter:
  rate: !env? FACET_WRITE_RATE              # interactive mutations/s, 0 = disabled
  burst: !env? FACET_WRITE_BURST            # 0 with a rate → max(1, rate * 2)
  bulk_rate: !env? FACET_BULK_WRITE_RATE    # 0 with rate > 0 → bulk shares interactive
  bulk_burst: !env? FACET_BULK_WRITE_BURST  # same defaulting rule
  max_concurrency: !env? FACET_WRITE_MAX_CONCURRENCY  # 0 = unlimited
  max_wait_ms: !env? FACET_WRITE_MAX_WAIT_MS          # default 2000
  replicas: !env? FACET_WRITE_REPLICAS                # effective rate = rate / replicas, default 1
```

Values are validated at boot (`Config#validate!`): a negative rate, `replicas < 1`, or a malformed integer stops the process. The effective config is logged once at startup (`Config#describe`), e.g. `write_limiter: disabled` or `write_limiter: interactive=10/s burst=20 bulk=shares-interactive max_concurrency=unlimited max_wait=2000ms replicas=1`.

## HTTP mapping

`WriteThrottled` is raised before any transaction opens. `JsonErrorHandler` renders it as `429 Too Many Requests` with `Retry-After: <seconds>` (rounded up) and the body `{"error": "write_throttled", "retry_after": n}`. The request wrote nothing, so the caller may re-issue it unchanged.

WebSocket frames (`/Ws`) are subscription-only — no document writes travel the socket — so there is no WebSocket write path to map today.

## Metrics

When the limiter is enabled, `Facet::Metrics` records:

- `facet_write_throttle_wait_seconds{class}` — histogram of checkout waits
- `facet_write_throttled_total{class}` — interactive requests refused
- `facet_write_mutations_total{class}` — mutations committed per transaction
- `facet_write_inflight` — gauge of free concurrency permits

See [`metrics.md`](metrics.md).
