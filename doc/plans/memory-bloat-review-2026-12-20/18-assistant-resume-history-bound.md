# MB-18 — Bound assistant resume history and define replay semantics

**Severity:** Medium
**Status:** Held for user input; no implementation remains for this item.

**Held decision:** Choose the history bound and replay semantics, including full-replay compatibility.

## Evidence
- `src/assistant/resume.cr:51-69` calls `Turn.list` and appends messages from every eligible turn. `src/assistant/turn.cr:343-354` provides no page bound.
- `src/assistant/resume.cr:90-121` builds a session JSON string from the full history array and parses each stored message.
- `src/assistant/config.cr:35-38` defines `max_history` as nullable and unlimited when nil. `src/assistant/config.cr:84-100` defaults it to nil.
- `src/assistant/config.cr:103-115` passes that setting to the agent config. The resume loader itself applies no history bound before `Turn.list`.

## Memory risk
Resume can hold all turn rows, parsed messages, the history array, and the session JSON string at the same time. The default setting does not bound this peak.

Byte-identical replay needs the same ordered eligible messages. A hard memory bound requires omission or a different loading design. Omission changes provider context and can change later output. The current array-based build cannot promise both properties.

## Fix plan
- Add a bounded resume path that reads eligible turns backward by `idx` until a message-byte budget is reached. Reverse the selected suffix before use.
- Mark the result as history-truncated. Never silently drop a prefix.
- Keep a separate explicit full-replay compatibility mode when byte-identical replay is required. Document that this mode is not hard-bounded.
- Validate the new budget and define its interaction with `max_history`.

## Acceptance tests
- The default bounded path loads only the selected suffix and reports truncation.
- Selected messages retain their original order and status filtering.
- Explicit full replay produces byte-identical session JSON for the compatibility fixture.
- An over-budget history cannot silently enter the bounded path.
- Invalid budget values fail configuration loading.
