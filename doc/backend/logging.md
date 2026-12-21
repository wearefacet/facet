# Logging

Application logging — one explicit, config-driven setup for every entry point (server and CLI). Output is JSON by default, aligned with the OpenTelemetry conventions so log lines, traces and metrics name the same service.

## Source files

- `src/logging.cr` — `Facet::Logging`: `setup`, the JSON and text formatters, the service and resource helpers
- `src/config.cr` — the `logs:` section (`LogsConfig`, `load_logs`)
- `src/http/request_log_handler.cr` — the structured per-request log line
- `src/http/domain_gate.cr` — sets the request's `domain` in the fiber log context
- `src/main.cr` — the call site (`CLI.run`) and the Redis URL hygiene rule

## The problem this solves

The `shrine` shard calls `Log.setup_from_env` at require time (`lib/shrine/src/shrine.cr`). `src/artifact/uploader.cr` requires shrine, and every entry point requires the artifact code — so the whole app inherited an env-driven setup nobody owned: level from `LOG_LEVEL` (default `info`), stdlib `Log::ShortFormat` to STDOUT, all sources. A bare Crystal program with no setup prints nothing, so all logging hung on that one transitive shard call — a shrine upgrade could silently remove it.

`Facet::Logging.setup` is the app's own binding. It runs from `CLI.run` (after the command list is resolved, before dispatch), requires the app code first — so shrine's require-time setup lands first — and then replaces it: `Log.setup` clears the builder before binding, so the explicit setup always wins.

## Config

The optional `logs:` section of `config.{env}.yml` (defaults shown):

```yaml
logs:
  format: json    # "json" (one JSON object per line) or "text" (stdlib short format)
  level: info     # trace | debug | info | notice | warn | error | fatal
  stream: stdout  # "stdout" or "stderr"
```

Every key is validated at load — an unknown value raises `ArgumentError` and stops the boot (fail loud, same pattern as the mail adapter gate). The section is absent in `config.test.yml`; the defaults apply. `config.dev.yml` keeps `format: text` so local development stays human-readable.

**`LOG_LEVEL` does not affect the app process** (config-only level — one source of truth). Shrine still reads it first at require time; the explicit setup then replaces the binding.

## Service identity and resource attributes

Service identity follows the OpenTelemetry conventions — the same variables the telemetry shard reads. There is **no `service` key in the Facet config**: the Helm chart sets these per customer.

| Variable | Effect on log lines |
| --- | --- |
| `OTEL_SERVICE_NAME` | The `service` field. Defaults to `facet`. |
| `OTEL_RESOURCE_ATTRIBUTES` | Comma-separated `key=value` pairs, emitted verbatim under `resource`. Malformed pairs are dropped. `service.name` is skipped — the service is its own field. |

`facet.tenant` and every other attribute stay **ordinary log attributes** (high cardinality). Which attributes become stream fields is a storage decision: set it in the collector or with VictoriaLogs ingestion headers (`VL-Stream-Fields`), so it changes without redeploying Facet. Promote only low-cardinality identity — `service.name`, `facet.cell`, the Kubernetes namespace — to stream fields.

```yaml
env:
  - name: OTEL_SERVICE_NAME
    value: facet
  - name: OTEL_RESOURCE_ATTRIBUTES
    value: deployment.environment=prod,facet.cell=cell-01,facet.tenant=acme
```

## JSON format

One JSON object per line:

```json
{"ts":"2026-12-02T10:00:00.123Z","level":"INFO","service":"facet","resource":{"deployment.environment":"prod","facet.cell":"cell-01"},"source":"facet.request","trace_id":"4bf92f3577b34da6a3ce929d0e0e4736","span_id":"00f067aa0ba902b7","domain":"crm","message":"200 GET /Api/crm/Contact 4.2ms","data":{"http":{"method":"GET","path":"/Api/crm/Contact","status":200,"duration_ms":4.2,"host":"facet.localhost"}}}
```

| Field | Content |
| --- | --- |
| `ts` | Entry timestamp, RFC-3339 UTC with milliseconds |
| `level` | Severity label (`INFO`, `WARN`, …) |
| `service` | `OTEL_SERVICE_NAME`, default `facet` |
| `resource` | Parsed `OTEL_RESOURCE_ATTRIBUTES` — only when non-empty |
| `source` | Log source (e.g. `facet.request`, `facet.http`, `kemal`) |
| `trace_id` / `span_id` | The active OpenTelemetry span on the emitting fiber — only when a span is active |
| `domain` | The request's domain, from the fiber log context — only when set |
| `message` | The entry message |
| `data` | Structured `&.emit` data — only when non-empty |
| `context` | The fiber-local `Log` context, minus `domain` — only when non-empty |
| `exception` | Object `{class, message, backtrace}` — only when the entry carries an exception; `backtrace` is capped at 15 frames |

Non-finite floats in `data` / `context` encode as `null`: strict JSON consumers reject `NaN` / `Infinity`.

`trace_id` is the active span's trace — process-local until inbound trace-context propagation lands (see [`telemetry.md`](telemetry.md)). Within one Facet process a log line, its span and its metrics correlate; it does not yet match an upstream gateway's trace.

## Request log

`Facet::HTTP::RequestLogHandler` replaces Kemal's request log handler: `Server.routes` sets `Kemal.config.logging = false` so the built-in handler never emits its plain-text `kemal` line, and registers the Facet handler in the slot Kemal reserves for it (position 1, right after `InitHandler`). It is the outermost Facet handler, so it wraps the whole middleware and routing chain and measures the end-to-end request time. It emits one INFO line per handled request on the `facet.request` source with the HTTP facts as entry data under `data.http`:

| Key | Content |
| --- | --- |
| `method` | HTTP verb |
| `path` | Request path (query string stripped by the artifact routes' own hygiene, see below) |
| `status` | Final response status code |
| `duration_ms` | End-to-end request time in milliseconds, from the request-log handler entry to the completion of the full handler chain |
| `host` | Request host |

Kemal's default plain-text request log on the `kemal` source no longer runs.

## Domain on every request line

`DomainGate` sets `domain` in the fiber log context for `/Api/:domain/...` requests, so every line emitted while the request runs — request log, `facet.http` error traces, service logs — carries the same `domain`. The context is restored after the request. Requests outside a domain path (system namespaces, `/Healthcheck`) carry no `domain`.

## Sources

Application code logs under `facet.*` (`Log = ::Log.for("facet.…")` per module); the request log is `facet.request`; Kemal framework lines (boot, shutdown) stay on `kemal`. The setup binds `*` (all sources) at the configured level.

## Log capture in specs

Specs never call `CLI.run`, so the spec suite keeps the require-time (shrine) setup — spec log output is unchanged. Deliberate exceptions live in the spec tree:

- `spec/logging_spec.cr` runs the formatters against isolated `Log::Builder` instances or hand-built `Log::Entry` values — never the global builder. `Log.setup` clears every binding on its target builder, so logging specs use an isolated builder.
- `spec/http/request_log_handler_spec.cr` binds a sync capture backend on the global builder for the `facet.request` source and unbinds it in the example, because the handler logs through the process-wide builder.
- `spec/dev/domain_watcher_spec.cr` binds a capture backend on the process-wide `Log.builder` in `before_suite`.
- `spec/shutdown_spec.cr` binds a capture `Log::IOBackend` on the process-wide `Log.builder` for the two shutdown sources (`facet.shutdown`, `facet.websocket.manager`) and removes the binding in its teardown. It uses the **sync dispatcher**: the default async dispatcher queues entries on a background fiber, and the example asserts on the buffer right after the SIGTERM — the entries must be on the buffer before the assertions run.

## Telemetry queue-drop logs

`OpenTelemetry::BatchExporter` writes a WARN entry for the first dropped trace and every 1024 drops. The message includes `dropped trace count: N`. The exporter's `dropped_count` getter keeps the exact total, and `pending_count` reports the current queue size. The rate limit prevents a full queue from creating one log entry per dropped trace.

## Hygiene rule

Log lines must never print credentials. The Redis URL may carry auth (`redis://:password@host`); the event-manager startup line logs `host:port/db` (built from the parsed URI), not the raw URL.
