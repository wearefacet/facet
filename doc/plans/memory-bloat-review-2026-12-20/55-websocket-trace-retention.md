# MB-55 — End WebSocket root traces at upgrade

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/telemetry/middleware.cr:30-52` keeps the HTTP root trace open across `call_next`.
- `src/websocket/route.cr:105-112` calls `conn.run` inside that middleware chain.
- `src/websocket/connection.cr:99-115` blocks in `@socket.run` until the socket closes.
- `lib/opentelemetry/src/opentelemetry.cr:29-64` appends each span to the current trace and exports only when the root ends.
- `lib/opentelemetry/src/api.cr:8-23` stores all child spans in the trace's `spans` array.
- `src/telemetry.cr:41-69` provides suppression for bulk loops, but the WebSocket route does not use it.

## Memory risk
- The root trace remains active for the full socket lifetime.
- Every child span appended to that trace remains reachable until disconnect.
- Span attributes and the final export payload can grow without a trace-level bound.

## Fix plan
1. End the HTTP root span at the WebSocket upgrade handoff.
2. Use short-lived traces for frame work when frame tracing is required.
3. Suppress high-volume child spans inside long-lived socket loops.
4. Guarantee trace reset on upgrade, disconnect, and error paths.

## Acceptance tests
- Keep a socket open while generating many child operations and assert no growth in a root trace's span array.
- Assert export and reset at upgrade handoff and after each short frame trace.
- Verify cleanup on normal disconnect and exceptional disconnect.
- Assert that ordinary HTTP request tracing remains unchanged.
- Verify that bulk suppression still prevents per-row span retention.
