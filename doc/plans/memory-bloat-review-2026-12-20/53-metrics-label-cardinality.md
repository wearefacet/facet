# MB-53 — Bound metrics label cardinality

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/http/metrics_handler.cr:36-45` uses the raw HTTP method as a label value.
- `src/http/metrics_handler.cr:17-24,56-65` already bounds route and status-class labels.
- `src/metrics.cr:104-137` stores each distinct label set in process-wide hashes.
- `src/metrics.cr:171-197` renders every stored series.
- `src/metrics.cr:199-204` marks full registry deletion as spec support only.
- `src/event/subscriber/stream.cr:433-440` labels message counters with the raw consumer name.
- `src/event/consumer_health.cr:35-47` removes health state on unregister, but does not remove metric series.

## Memory risk
- Distinct HTTP method tokens can mint permanent request series.
- Distinct consumer names can mint permanent message series.
- Consumer unregister leaves the rendered metric state behind.
- Registry memory and scrape output grow with historical label values.

## Fix plan
1. Map HTTP methods through a fixed allowlist and use `other` for every other token.
2. Add a production deletion API for one metric label set in both series and histogram stores.
3. Call that API when a consumer unregisters. Delete only series owned by that consumer.
4. Use a bounded consumer-label roll-up where deletion alone cannot bound active cardinality.

## Acceptance tests
- Send standard and nonstandard method tokens and assert that only allowlisted values create series.
- Register a consumer, record messages, unregister it, and assert that its series leave the render output.
- Assert that registry size returns to the baseline after consumer removal.
- Verify that route and status-class labels keep their current bounded values.
- Exercise the active consumer-label cap with many simultaneous names.
