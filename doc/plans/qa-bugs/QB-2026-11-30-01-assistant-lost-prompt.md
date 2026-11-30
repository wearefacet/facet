# QB-2026-11-30-01 — The assistant drops the user prompt on a reopen

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H1E888JMVTZNC8S7N8PXMFM9`      |
| Title      | bug agent                                                 |
| Status     | open → **verified**                                       |
| Filed      | 2026-11-26                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | frontend — assistant chat panel                           |
| Severity   | 🟠 data loss (the user's prompt is lost)                  |
| Reporter   | QA                                                        |

## Problem

The user asked the assistant, in a conversation, to import contacts. The assistant
answered with an error. The error told the user to close and reopen the
assistant, and said the request was still processing.

The user closed and reopened the assistant. The window showed an error (see the
screenshot on the issue). It recovered by itself after about one second, but
**the user's last prompt was lost**.

The user does not know the root cause. This file states the probable cause from
source review; it does not reproduce the fault on a live instance.

## Verified behaviour in the code

The "reopen" path is `handleSelect` in
`frontend/src/lib/components/features/chat/ChatPanel.svelte`.

1. A reopened conversation with a `running` server row takes the orphaned-turn
   branch (`ChatPanel.svelte:360-371`): it sets `busy`, locks the composer
   (`orphanLocked = true`), and starts `watchOrphanedTurn` on the catch-up poll
   (`frontend/src/lib/assistant/catchup.ts`).
2. The catch-up poll runs on a **3 s interval with a 180 s budget**
   (`DEFAULT_CATCHUP_OPTIONS`, `catchup.ts:41-46`). Its first resolution check
   runs before the first sleep, so a turn that settled already resolves at once.
   A turn that is **still generating** stays in the `timeout` outcome: the note
   keeps its partial text plus the still-generating marker, and the user waits
   for the next poll.
3. The composer stays locked and `busy` for the whole watch. The user cannot
   type a new prompt during that time. If the watch ends in `timeout`, the
   composer stays `busy` (no reset on that branch) until the user reopens the
   conversation.

So the code does show the "still processing" state and keeps the input locked.
That part is by design and is honest.

**The lost prompt is not explained by this code.** The prompt text the user
typed lives in a local draft, not in the server turn row. The reopen path
rebuilds the thread from `listTurns` (server truth, `ChatPanel.svelte:350-352`).
Nothing in the reopen path writes the local draft back into the rebuilt turn
list. The draft is kept in the component state of `ChatPanel`, which is
destroyed when the assistant window closes. A closed window therefore discards
any typed-but-unsent draft.

The issue is a **two-part defect**:

- **Part A — lost draft.** A typed prompt is not persisted across an assistant
  close/reopen. It must survive the window close.
- **Part B — the error is opaque.** The error told the user to close and reopen,
  which is the action that loses the draft. An error path must not ask the user
  to destroy local state.

## Way to fix

**Part A — keep the draft.**

- Persist the composer draft per conversation in `sessionStorage`, under a
  `facet.assistant.draft.<conversationId>` key, with the same SSR-safe helpers
  as `assistantWindowState.ts` (`readBool` / `writeBool` pattern — add
  `readString` / `writeString`).
- Restore the draft when `ChatPanel` mounts or the conversation is selected, and
  clear the key after a successful send.
- Add a story play function in `ChatPanel.stories.svelte`: type text, unmount,
  remount, expect the text in the input.

**Part B — do not lose state on an error.**

- Change the assistant error copy (the error that tells the user to close and
  reopen) so that it never asks for a state-destroying action while a draft
  exists. Prefer "the request is still running — wait or open the conversation
  list", which the orphaned-turn watch already supports.
- If a turn ends in the catch-up `timeout` outcome, release `busy` (keep the
  still-generating note) so the user can type again. Today the branch leaves the
  composer locked.

**Files:** `frontend/src/lib/components/features/chat/ChatPanel.svelte`,
`frontend/src/lib/components/features/chat/assistantWindowState.ts` (add the
string helpers), `frontend/src/lib/components/features/chat/ChatPanel.stories.svelte`.

## Open question for triage

The reporter did not say whether the prompt was already **sent** (a running
turn) or only **typed** (a draft). If it was sent, the backend turn row keeps
`request_messages`, so the prompt is in the history and the "lost" part is only
the on-screen rebuild. Part A fixes the typed case. Confirm the case before
work starts; both parts stay valid fixes.
