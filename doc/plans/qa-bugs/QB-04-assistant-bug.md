# QB-04 — bug agent (assistant error and lost prompt)

- **Issue:** `06H1E888JMVTZNC8S7N8PXMFM9`
- **Status:** FIXED (lost prompt draft) / NEEDS DATA (the transient error)
- **Severity:** medium (assistant UX)
- **Verified against:** HEAD `a5bf798`, branch `0.2.5`

## Reported problem

While importing contacts with the assistant, an error appeared after a prompt. The agent asked the
user to close and reopen it. On reopen an error screen showed (screenshot), then the panel recovered
by itself after about one second — but the last prompt was lost. Root cause unknown.

## Verification

Two symptoms are in the report.

### Lost prompt draft — FIXED

Commit `2d53f84` persists the composer draft. `frontend/src/lib/components/features/chat/assistantWindowState.ts`
stores a per-conversation draft in `sessionStorage` (`facet.assistant.draft.<conversationId>`, with a
`new` sentinel for the not-yet-created conversation). `ChatPanel.svelte` reads it on mount
(`readAssistantDraft`), writes it on every change (`writeAssistantDraft`), and clears it on a
successful send (`clearAssistantDraft`). So a typed-but-unsent prompt survives a close/reopen.

### Transient error screen — NEEDS DATA

The self-healing error matches the assistant's orphaned-turn path: closing the panel while a turn is
still generating leaves the backend turn running, and reopening shows a transient error until the
orphan-watch re-syncs. The screenshot alone does not identify the failing call. The triage comment
on the issue already asked for: browser console around the error, the failing
`/Api/…/Assistant/…` request (status + body), and the conversation row status.

## Assessment

The concrete, reproducible harm (a lost prompt) is fixed. The transient error is a reconnect/streaming
race that needs a live capture to root-cause. It does not cause data loss now that the draft
persists.

## Next action

- **Ask the reporter** for a fresh capture (console + network + conversation status) if the error
  still appears on `0.2.5`.
- If no capture arrives, close as "lost prompt fixed; transient reconnect error is cosmetic".
- **Investigate** the orphaned-turn re-sync path in `frontend/src/lib/components/features/chat/` and
  the backend assistant turn handler, to see whether the transient error state can be suppressed
  while the watch is re-syncing.
