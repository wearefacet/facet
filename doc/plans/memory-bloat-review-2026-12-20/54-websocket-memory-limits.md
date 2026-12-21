# MB-54 — Limit WebSocket memory use

**Severity**: High
**Status:** Held for user input; no implementation remains for this item.

**Held decision:** Recheck the deployed Crystal stdlib and inbound WebSocket buffering contract before transport changes.

## Evidence
- `src/websocket/manager.cr:61-69,95-124` tracks every connection without a global cap.
- `src/websocket/route.cr:105-112` tracks the connection and then blocks in `run`.
- `src/websocket/connection.cr:73-94` provides an existing 64-message outgoing mailbox cap.
- `src/websocket/connection.cr:142-164` parses a full JSON frame and maps every argument without an application cap.
- `src/websocket/connection.cr:212-251` has no per-connection subscription cap. Lines 235-241 cap only collection subscribers.
- `src/websocket/connection.cr:287-299` already cleans up subscriptions, tracking, mailbox, and socket state.
- Library check: the installed Crystal `HTTP::WebSocket` buffers a full message before `on_message`. No library message-byte cap was found in that version. `src/websocket/connection.cr:29-32` selects this stdlib class.

## Memory risk
- Many sockets can retain connections, fibers, mailboxes, and subscription sets.
- One connection can register an unbounded number of channels.
- Large frames can retain full JSON trees and argument arrays.
- An application check inside `handle_frame` runs after the stdlib has buffered the message.

## Fix plan
1. Add a global connection cap at upgrade admission and release it during cleanup.
2. Add a per-connection subscription cap before registration.
3. Add application frame-byte and argument-count limits.
4. Enforce the inbound byte limit in the transport, proxy, or stdlib read path so fragmented messages are bounded before full buffering.
5. Preserve the existing mailbox, collection-subscriber, and cleanup safeguards.

## Acceptance tests
- Open connections up to the global cap and assert rejection of the next connection.
- Assert that disconnect releases the global slot.
- Exceed the per-connection subscription cap and assert a protocol error without socket leakage.
- Reject oversized frames and argument arrays.
- Send a fragmented oversized message and assert the transport-level byte bound.
- Recheck the deployed Crystal stdlib and retain the existing mailbox and collection-cap specs.
