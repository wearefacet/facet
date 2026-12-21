# Metrics

In-process metrics registry exposed on `GET /metrics` in the Prometheus text exposition format 0.0.4.

## Source files

- `src/metrics.cr` — `Facet::Metrics`: the registry (`inc` / `set` / `value` / `delete` / `render` / `reset`) and the metric catalog
- `src/metrics_collectors.cr` — `Facet::MetricsCollectors`: the tenant-wide scrape-time collectors and their TTL cache
- `src/cron/metrics_active_accounts_trim.cr` — `Cron::MetricsActiveAccountsTrim`: scrape-independent Redis maintenance for active accounts
- `src/http/metrics_route.cr` — `HTTP::MetricsRoute`: the scrape endpoint plus the scrape-time gauges
- `src/http/metrics_handler.cr` — `HTTP::MetricsHandler`: the request counter and latency histogram middleware

## Why in-process

The OpenTelemetry shard carries a traces-only API — no metrics. The registry is a small, local series store (counters and gauges keyed by metric name plus a bounded label set, mutex-guarded) — the same posture as `Event::Loss` and `Event::ConsumerHealth`: process-wide, reset on restart, no new shard dependency. Counters are per process; multi-instance deployments scrape every instance and Prometheus does the aggregation.

## Registry API

```crystal
Facet::Metrics.inc("facet_jobs_enqueued_total", {"kind" => kind})     # counter, +1
Facet::Metrics.inc("facet_events_published_total", by: 3)            # counter, +3
Facet::Metrics.set("facet_event_lag_max", lag)                       # gauge, absolute value
Facet::Metrics.value("facet_jobs_failed_total", {"kind" => "x"})     # current value (specs / diagnostics)
Facet::Metrics.delete("facet_jobs_failed_total", {"kind" => "x"})    # remove one label set
Facet::Metrics.render                                                # exposition body
Facet::Metrics.reset                                                 # spec support only
```

`render` emits one `# HELP` / `# TYPE` pair per metric name (names sorted), then one sample per series sorted by label set. Label values are escaped (`\`, `"`, newline). Catalog-less names render as counters with a generic help line. Integer-valued series render without a decimal point. `delete` removes one name and label set from both the series and histogram stores, and removes an empty metric family. A later observation can create the label set again.

## Scrape topology

`GET /metrics` is whitelisted in `AuthHandler::PUBLIC_ROUTES` — **no auth, by decision** (D1). The dev Caddyfile does not route `/metrics` to the backend, so the endpoint is not reachable through the public origin; the scrape address is the backend origin on the private network (e.g. `http://127.0.0.1:3000/metrics`). Content type: `text/plain; version=0.0.4; charset=utf-8`.

## Per-process vs tenant-wide series

Every series belongs to one of two kinds:

- **Per-process** — counters, histograms, and gauges about this process. Each pod reports its own value; Prometheus sums them across pods (`sum by (tenant)`). The HELP line ends with `Per-process: aggregate with sum.` when the kind is marked.
- **Tenant-wide** — gauges read from shared state (PostgreSQL, Redis). Every pod reports the same value; read them with `max by (tenant)`. The HELP line ends with `Tenant-wide: aggregate with max.`

## Scrape-time collectors

`Facet::MetricsCollectors` holds the tenant-wide collectors. Each collector caches its value in-process with a TTL and refreshes lazily at scrape time. A refresh runs in a bounded fiber with a 100 ms timeout. On a failure or timeout, the scrape keeps the last value, increments `facet_metrics_collect_errors_total{collector}` once per attempt, and logs one WARN. A refresh never fails `/metrics` and never blocks it past the timeout. SQL runs on the read-only pool (`Database.with_db(:read_only)`). No cron task refreshes these count caches: a cron task holds a lease and runs on one instance only. Separate maintenance trims the active-account Redis set without a scrape.

- `ActiveAccounts` (TTL 30 s) — sorted set `metrics:active_accounts` in Redis (`account_id -> last-seen unix timestamp`). `AuthHandler` touches an account when it resolves an authenticated account context (browser session, API key, or app-scoped). The touch is throttled per process and account to one `ZADD` per 60 s. One Lua script runs `ZADD` and `EXPIRE` together. The key TTL is 605100 s (7 d plus 5 min). Anonymous and system contexts never touch. A failed touch logs at DEBUG and never fails the request. The first real touch in each process starts a local fiber that evicts throttle entries older than 60 s every 60 s. `Cron::MetricsActiveAccountsTrim` also runs `ZREMRANGEBYSCORE` without a scrape; the scrape keeps the same trim as a backstop, then runs one `ZCOUNT` per window (`5m`, `1d`, `7d`). The task id is `metrics.active_accounts_trim`, its config key is `metrics.active_accounts_trim_cron`, and its default schedule is `*/5 * * * *`. `Cron::Tasks.boot_entries` reads the `metrics.active_accounts_trim_cron` key and registers the task for the scheduler and `cron:list`.
- `Artifacts` (TTL 300 s) — `SELECT coalesce(sum(size), 0), count(*) FROM artifacts WHERE deleted_at IS NULL` on the read-only pool.

## Metric catalog

Counters (hooks in existing code):

| Metric | Labels | Hook |
| --- | --- | --- |
| `facet_events_published_total` | — | `Event::Manager#publish_resource_event` + `#publish`, after the successful `xadd` |
| `facet_messages_processed_total` | `consumer` | `Subscriber::Stream#process_messages_for_channel`, per message after `process_message` — consumers report under one of five bounded roll-up labels; the last active owner removes a roll-up series on unregister |
| `facet_jobs_enqueued_total` | `kind` | `Jobs::Worker#enqueue` + the `Jobs::Manager` enqueue-only branch — one increment per inserted row, whichever path staged it |
| `facet_jobs_claimed_total` | `kind` | `Jobs::Worker#tick`, per claimed row |
| `facet_jobs_succeeded_total` / `facet_jobs_failed_total` | `kind` | `Jobs::Worker#write_result`, by `result.status` |
| `facet_jobs_abandoned_total` | `kind` | `Jobs::Worker#run_maintenance`, per lease-swept row |
| `facet_http_requests_total` | `method`, `route`, `status_class` | `HTTP::MetricsHandler`, registered **first** in the middleware stack so it wraps every other handler and reads the final status after `call_next` |
| `facet_assistant_tokens_total` | `direction`, `estimated` | `Assistant::Stream::Session#insert_usage_row`, after `Usage.insert` — one increment per written row and token direction, with the row's estimate flag. No increment when the row is skipped |
| `facet_metrics_collect_errors_total` | `collector` | `MetricsCollectors::TtlCache#refresh`, once per failed or timed-out refresh attempt |
| `facet_db_checkout_total` | `database`, `role` | `Database.with_connection`, per pool checkout (pin reuse never counts). `database` names the route-table entry (back-compat single pool: `main`); `role` is `rw` or `ro`. The series is the pool-sizing input — tune `max_pool_size` from the observed checkout rate and the escalation paths (a nested rw block inside a ro scope holds two connections per fiber for its duration) |
| `facet_db_read_route_total` | `target`, `reason` | `Database.route_read` via `record_read_route`, one per read-routing decision on an entry with a read replica — a same-URL `replica:` (no watermark) never routes and never emits. See [`read-replica.md`](read-replica.md) |
| `facet_db_poisoned_discards_total` | — | `PG::Connection#release` (`src/database/wire_guard.cr`), when a connection is closed instead of pooled because a response was still queued on its socket. Any increment means a code path abandoned a result set — see [`workflow.md`](workflow.md) → Database quirks |
| `facet_cron_task_runs_total` | `task` | `Cron::Scheduler#spawn_fire`, in the task fiber after the block returns without raising — one increment per successful fire, next to the INFO completion line |
| `facet_cron_task_failures_total` | `task` | `Cron::Scheduler#spawn_fire`, in the task-fiber rescue |
| `facet_cron_task_lease_skips_total` | `task` | `Cron::Scheduler#spawn_fire`, per dispatch skipped because another instance holds the tick lease |
| `facet_fiber_restarts_total` | `fiber` | `Util::FiberSupervisor#supervise`, per supervised restart — covers every long-lived fiber (stream consumers, cache subscribers, fanout, cron/hooks/jobs loops, dev watcher) |
| `facet_fiber_loop_errors_total` | `fiber` | The long-lived loop rescues: `PatternSubscriber#run`, `Fanout#run` + resubscribe pass + command drain, `Hooks::Scheduler` tick, `Jobs::Worker#tick`, `Dev::DomainWatcher#poll_once` — one increment per rescued loop turn |
| `facet_write_throttled_total` | `class` | `Database.acquire_write_slot`, per interactive checkout refused with `WriteThrottled` |
| `facet_write_mutations_total` | `class` | `Database.settle_write_limiter`, per committed transaction (the `mutation_count` of the transaction) |

Histograms (recorded via `Facet::Metrics.histogram_observe`, rendered as `_bucket` / `_sum` / `_count`):

| Metric | Labels | Hook |
| --- | --- | --- |
| `facet_http_request_duration_seconds` | `route` | `HTTP::MetricsHandler#record`, in the `ensure` block, from `Time.instant` elapsed time; skips `/Ws` and `/metrics` |
| `facet_write_throttle_wait_seconds` | `class` | `Database.acquire_write_slot`, per sleep a checkout spends waiting on the write limiter |
| `facet_db_replica_wait_seconds` | — | `Database.route_read`, one observation per min-LSN read that reaches the wait — the seconds a read waited for the replica to replay its minimum |
| `facet_db_replica_healthy` | `database` | `HTTP::MetricsRoute.collect_gauges` (scrape-time), from `Database.each_replica_watermark` — `1` when the breaker is closed and the last watermark poll is fresh, else `0` |
| `facet_db_replica_lag_bytes` | `database` | `HTTP::MetricsRoute.collect_gauges` (scrape-time), from `Database.each_replica_watermark` — primary WAL position minus replica replay position, in bytes, at the last poll |
| `facet_db_ro_fallback` | `database` | `HTTP::MetricsRoute.collect_gauges` (scrape-time), from `Database.each_replica_watermark` — `1` while the breaker is open (reads served from the fallback pool), else `0` |

The write-limiter series are always emitted: an enabled limiter reports its effective per-pod values, and a disabled limiter (the default) reports `0` for every series. See [`write-limiter.md`](write-limiter.md). The read-replica series are emitted only when a true replica is configured.

Label value sets:

| Label | Values |
| --- | --- |
| `consumer` | Fixed roll-up values: `stream`, `replication`, `hooks`, `webhook`, `sidecar`. Consumer-group names do not enter this label |
| `kind` | Registered job kinds (`webhook_delivery`, `document_export`, `document_import`) |
| `method` | `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`, `TRACE`, `CONNECT`, `QUERY`; every other token collapses into `other` |
| `route` | First path segment, one of a fixed set: `/Api`, `/OAuth`, `/A`, `/auth`, `/Ws`, `/.well-known`, `/Healthcheck`, `/metrics` — anything else collapses into `other` (request scanners cannot mint label values). The domain segment collapses into `/Api` (tenant cardinality stays out) |
| `target` | Read-routing target: `ro` (the replica pool) or `rw` (the primary pool) |
| `reason` | Read-routing reason, one of a fixed set: `no_replica`, `in_tx`, `primary_required`, `unhealthy`, `no_min_lsn`, `caught_up`, `timeout`, `ro_error` — the routing table in [`read-replica.md`](read-replica.md) |
| `status_class` | `1xx` … `5xx` |
| `direction` | Assistant token direction: `input`, `output` |
| `estimated` | Assistant usage estimate flag: `true`, `false` |
| `window` | Active-account window: `5m`, `1d`, `7d` |
| `collector` | Scrape-time collector name: `active_accounts`, `artifacts` |
| `version` | `FACET_VERSION`, embedded from `shard.yml` at compile time |
| `commit` | `FACET_GIT_COMMIT` Docker build arg, or `unknown` when it is absent |
| `task` | Registered cron task ids (`sidecar.reconcile`, `mutations.compaction`, …) |
| `fiber` | Supervised fiber names — a bounded per-process set (`Event Stream Subscriber (hr)`, `Event Stream Liveness (hr)`, `DoctypeCache Subscriber (<service_id>)`, `Fanout Subscriber (<service_id>)`, `Fanout Command Drain (<service_id>)`, `Cron Scheduler`, `Hooks Scheduler`, `Jobs Worker`, `Dev Domain Watcher`). The service-id suffix is a per-boot ULID (`Facet::Service`): bounded per process, one new label value per subsystem per restart |
| `class` | Write request class: `interactive`, `bulk`, `system` (`Facet::WriteClass`); the write-limit gauges use `interactive` and `bulk` |

Gauges and scrape-sourced counters (no hooks — rendered from existing state at each scrape, in `MetricsRoute.collect_gauges`):

| Metric | Type | Scope | Source |
| --- | --- | --- | --- |
| `facet_event_loss_publish_flush_failures_total` | counter | per-process | `Event::Loss.snapshot` |
| `facet_event_loss_publish_events_dropped_total` | counter | per-process | `Event::Loss.snapshot` |
| `facet_event_loss_messages_dropped_total` | counter | per-process | `Event::Loss.snapshot` |
| `facet_consumer_consecutive_failures{name}` | gauge | per-process | `Event::ConsumerHealth.snapshot` |
| `facet_consumer_restarts_total{name}` | counter | per-process | `Event::ConsumerHealth.snapshot` |
| `facet_event_lag_max` | gauge | per-process | `Cron::EventLagCheck.max_lag` |
| `facet_write_inflight` | gauge | per-process | `Database.acquire_write_slot`, the free permits of the concurrency semaphore after acquisition (set only when a cap is configured) |
| `facet_active_accounts{window}` | gauge | tenant-wide | `MetricsCollectors::ActiveAccounts.collect` (TTL 30 s) |
| `facet_artifact_bytes` | gauge | tenant-wide | `MetricsCollectors::Artifacts.collect` (TTL 300 s) |
| `facet_artifacts` | gauge | tenant-wide | `MetricsCollectors::Artifacts.collect` (TTL 300 s) |
| `facet_build_info{version,commit}` | gauge | per-process | Set once at boot and re-emitted at scrape; always `1` |
| `facet_write_limit_rate{class}` | gauge | per-process | `WriteLimiter::Config#effective_rate` / `#effective_bulk_rate`; `0` when disabled |
| `facet_write_limit_burst{class}` | gauge | per-process | `WriteLimiter::Config#effective_burst` / `#effective_bulk_burst`; `0` when disabled |
| `facet_write_limit_replicas` | gauge | per-process | `WriteLimiter::Config#replicas`; `0` when disabled |
| `facet_write_limit_max_concurrency` | gauge | per-process | `WriteLimiter::Config#max_concurrency`; `0` when disabled |
| `facet_process_start_time_seconds` | gauge | per-process | `HTTP::Healthcheck::STARTED_AT.to_unix` |
| `facet_gc_heap_bytes` | gauge | per-process | `GC.stats.heap_size` at scrape time |
| `facet_gc_heap_free_bytes` | gauge | per-process | `GC.stats.free_bytes` at scrape time |
| `facet_gc_heap_max_bytes` | gauge | per-process | Effective `GC_MAXIMUM_HEAP_SIZE` env, else `memory.max_heap_mb`, else `0` when uncapped |

## Cardinality policy

Labels must come from bounded sets — the sets above and declared in the catalog. HTTP methods and message-consumer labels are normalized at runtime. Health metrics keep the raw `name` label for the active per-consumer health view; unregister deletes that consumer's health series. A label with unbounded cardinality (document id, tenant, path) must never reach `inc` / `set`.

## Deliberately not here

- `facet_jobs_pending` (queue depth) — needs a scrape-time DB query; can be added later without breaking the registry.
- Per-domain or per-doctype breakdowns — the label set stays bounded to fixed values.
- Database size and Valkey memory — read them from the PostgreSQL and redis exporters.
