# MB-56 — Bound the OTLP exporter queue

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `lib/opentelemetry/src/exporter.cr:19-53` sends every trace into the batch buffer.
- `lib/opentelemetry/src/exporter.cr:55-81` uses `max_size` as a drain threshold, not a pending-queue bound.
- `lib/mpsc/src/mpsc.cr:5-24` backs that buffer with an unbounded `Deque`.
- `lib/opentelemetry/src/exporter.cr:88-136` has a bounded HTTP channel of 100 and performs a synchronous `post`.
- `lib/opentelemetry/src/exporter.cr:99-116` sets no HTTP read, write, or connect timeout.
- `src/telemetry.cr:143-183` checks only a TCP handshake at boot and falls back to `NullExporter` on connection failure.

## Memory risk
- A slow HTTP export can fill the bounded HTTP channel and block the batch drain.
- The batch drain then stops reading the unbounded MPSC queue.
- Pending traces and their spans can grow while the collector remains slow.
- A successful TCP probe does not detect a slow HTTP response.

## Fix plan
1. Replace the pending MPSC queue with a bounded, non-blocking producer queue.
2. Define a counted drop policy for telemetry when the queue is full.
3. Set HTTP connect, read, and write timeouts on every exporter client.
4. Keep `max_size` as the batch threshold and retain the boot fallback for TCP refusal.

## Acceptance tests
- Block the HTTP exporter and fill the pending queue. Assert the capacity bound and drop counter.
- Assert that producers do not wait without bound when the queue is full.
- Use a slow HTTP server and assert that read and write timeouts restart the drain.
- Verify that `max_size` still controls batch size only.
- Verify that TCP connection refusal still selects `NullExporter`.
