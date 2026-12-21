# Notifications

The in-app notification store: per-account messages in the `notifications`
table, produced by doctype Lua scripts, read and dismissed by the recipient
through self-service HTTP routes. A notification is **not** event-sourced —
it is a derived side effect, not an auditable business event — so it lives
outside `projections` / `mutations`, following the `account_settings` precedent.
There is no `core.Notification` doctype.

The recipient's `notifications.in_app` account setting (see
[`settings.md`](settings.md) → Key registry) gates the recipient's client-side
delivery — the bell, the badge poll, the WebSocket subscription. The gate is
presentation-only: `Send` inserts unconditionally, so nothing is lost while
the preference is off, and re-enabling shows what accrued. See
[`frontend/notifications.md`](../frontend/notifications.md) → Preference gate.

**Source files:**

- `src/notifications.cr` — namespace root
- `src/notifications/send.cr` — `Notification::Send` (the single write path)
- `src/notifications/queue.cr` — `Notification::Queue` (the deferred producer path: enqueue validation + drain)
- `src/notifications/list.cr` — `Notification::List`
- `src/notifications/mark_read.cr` — `Notification::MarkRead`
- `src/notifications/invoke_action.cr` — `Notification::InvokeAction`
- `src/notifications/routes.cr` — `Notification::Routes`
- `src/notifications/email_channel.cr` — `Notification::EmailChannel` (mode read, recipient gate, links, doctype label)
- `src/notifications/instant_email_job.cr` — `Notification::InstantEmailJob` (kind `notification_email`)
- `src/notifications/digest_email_job.cr` — `Notification::DigestEmailJob` (kind `notification_digest`)
- `src/cron/notification_email_digest.cr` — `Cron::NotificationEmailDigest` (the hourly sweep, task `notifications.email_digest`)
- `src/emails/notification_instant_email.cr`, `src/emails/notification_digest_email.cr` — the two email classes (en/fr)
- `src/document/lua_notification_helpers.cr` — `LuaNotificationHelpers` (the `notification.*` Lua global)
- `db/migrations/0009_notifications.sql` — table, indexes, FK
- `db/migrations/0015_notification_email.sql` — the two email-state columns
- `db/migrations/0020_notification_digest_claim_token.sql` — the bounded digest claim token

## Storage

`notifications` (see `db/migrations/0009_notifications.sql`):

| Column | Type | Notes |
|---|---|---|
| `id` | text | ULID, generated Crystal-side |
| `account_id` | text | The recipient — bare `iam.Account` id. No FK: the store is a standalone side table; the enqueue-time account check is the producer guard |
| `domain`, `doc_type`, `doc_id` | text | The source document the notification points at; the frontend routes a click back to it |
| `kind` | text | Free-form discriminator (max 64 chars) |
| `icon` | text | Optional icon name (max 32 chars) |
| `title` | text | Required, max 256 chars |
| `body` | text | Longer text, defaults to empty string |
| `data` | jsonb | Structured context, defaults to `{}`. The reserved `download` key (a same-origin path) stages a file the recipient's panel offers as a download — the export jobs write it; see [`frontend/notifications.md`](../frontend/notifications.md) |
| `actions` | jsonb | Array of action descriptors, defaults to `[]` |
| `app_id` | text | The `app.App` whose token produced the notification (`oauth_app` / `app_api_key` channel); `NULL` means Facet itself — a browser session, MCP, a personal API key, or an internal write. Indexed (`notifications_app_idx`), so an app lists its own notifications with a plain filter. No FK |
| `read_at` | timestamp | Nullable — `NULL` means unread |
| `actioned_at` | timestamp | Nullable — set on the first successful action; `NULL` means the actions are still live |
| `email_state` | varchar(16) | Nullable — `NULL` means no email decision taken (pending); `'sent'` means a job claimed the row; `'skipped'` means it will never be emailed. Added by migration `0015` |
| `email_at` | timestamp | Nullable — when `email_state` was set. Observability only |
| `digest_claim_token` | text | Nullable — the active digest job's claim token. Delivery, release, and skip clear it |
| `created_at` | timestamp | `now()` at insert |

Indexes: `notifications_account_unread_idx` (partial, `(account_id, created_at DESC, id DESC)` `WHERE read_at IS NULL`) serves the unread badge; `notifications_account_all_idx` (full, same columns) serves the paginated list; `notifications_app_idx` (`(app_id, created_at DESC, id DESC)` `WHERE app_id IS NOT NULL`) serves the per-app list; `notifications_email_pending_idx` (partial, `(account_id, created_at)` `WHERE email_state IS NULL`) serves the email sweep and jobs; `notifications_digest_claim_token_idx` (partial, `digest_claim_token` `WHERE digest_claim_token IS NOT NULL`) serves token-based claim updates. Ordering is always `created_at DESC, id DESC` — the ULID tiebreaker makes pagination deterministic for rows sharing a millisecond. This is an invariant of the API; no `sort` parameter is accepted.

Action descriptors are `{ key, label, variant?, confirm? }`. Every descriptor is a named doctype action on the notification's source document — the descriptor does not repeat the document reference. Keys starting with `__` are reserved; `__read` is the dismiss control and only lives on the HTTP route (`Send` rejects them at write time).

Actions are **one-shot per notification**: the first successful invocation stamps `actioned_at` and consumes every action on the row — the frontend disables all action buttons once it is set (UI/UX double-fire prevention), and `InvokeAction` rejects any later invocation with `409`. Dismissal (`read_at`) does not consume actions.

## Public API

```crystal
# Send one notification (the single write path — every producer goes through it).
Facet::Notification::Send.send(
  db, account_id, domain, doc_type, doc_id,
  kind, title,
  icon: nil, body: "", data: JSON::Any.new({} of String => JSON::Any),
  actions: [] of Facet::Notification::Action,
) # => SendResult(id, created_at)

# List one account's notifications (newest first).
items, count, more = Facet::Notification::List.list(
  db, account_id, only_unread: false, kind: nil, page: 1, per_page: 20)
items, count, more, next_page = Facet::Notification::List.list_with_next_page(
  db, account_id, only_unread: false, kind: nil, page: 1, per_page: 20)
Facet::Notification::List.unread_count(db, account_id) # => Int32

# Mark one / all read.
Facet::Notification::MarkRead.mark_read(db, account_id, id)   # => Bool
Facet::Notification::MarkRead.mark_all_read(db, account_id)   # => Int32 (rows affected)

# Execute a notification's action under the recipient's RBAC context.
outcome = Facet::Notification::InvokeAction.invoke_action(
  db, account_id, id, action_key, auth_context, args)
outcome # => InvokeResult(result: JSON::Any, read_at: Time, actioned_at: Time)
```

Semantics:

- `Send` raises `ArgumentError` on blank `account_id` / `kind` / `title`, on oversized `kind` / `icon` / `title`, and on `__`-prefixed action keys. A non-existent `account_id` surfaces as a PG foreign-key violation, unwrapped. `Send.validate!` is public — the queue reuses it as the authoritative validator at enqueue time.
- `list` keeps the released `{Array(Item), Int32, Bool}` return. `list_with_next_page` adds a fourth `Bool` for the HTTP route. In `meta`, `count` is the released capped count from the page offset, not the page size or an exact global total. `more` reports count-cap truncation. `next_page` reports whether the existing row probe found a continuation. `more` and `next_page` are independent; the frontend uses only `next_page` for continuation.
- `mark_read` is scoped by `account_id` and idempotent — it returns `true` only when an unread owned row transitioned.
- `InvokeAction` resolves the notification, verifies ownership, and finds the descriptor by `key` — in that order, with the one-shot guard between ownership and the key lookup: a notification whose `actioned_at` is set rejects every key with `409` (`InvokeAction::AlreadyActioned`), even a key it never had. It then dispatches through `Document::Action` — the same path `POST /Api/:domain/:doctype/:id/:action` takes (the action name is the one path segment after the document id; see [`http-layer.md`](http-layer.md) → Document routes). RBAC is enforced at execute time: a notification action is not a privilege escalation. On success the notification is marked read and `actioned_at` is stamped; a pre-existing `read_at` is preserved.

## Deferred producer queue

Notifications are low-quality data: a lost notification is acceptable, a notification that breaks a business mutation is not. Producers therefore never insert directly — `Notification::Queue` is the deferred path:

- `Queue.enqueue(queue, db, account_id, kind, title, icon:, body:, data:, actions:, doc_ref:)` validates synchronously and appends a `Pending` to the producer's queue. Nothing is inserted. It runs `Send.validate!` (the authoritative validator), a `doc_ref` format check (`nil`, or a qualified `{domain}.{Doctype}.{id}` via `DocURI`), and a cheap indexed `iam.Account` existence check — a typo'd account id raises `ArgumentError` at enqueue instead of a silent drop at drain.
- `Queue.drain(db, pending, domain, doc_type, self_doc_id)` applies the queue after the owning operation's mutation persists, on the same connection. `doc_ref = nil` resolves to the operation's own coordinates; an explicit `doc_ref` resolves via `DocURI`. Each insert goes through `Send.send` inside `Database.with_transaction(db)` — standalone its own transaction, inside an ambient transaction a savepoint — so one failed notification is logged (via `Log.for("facet.notifications")`) and dropped without aborting the already-persisted mutation or its sibling notifications. A crash between commit and drain loses the queued notifications; a transactional outbox is out of scope.

Queue scope is one queue per script evaluation context (one `ScriptContext`). A nested `document.create` inside a hook drains its own queue when the child operation persists; the parent's queue stays pending until the parent's own operation persists. The drain points are `Document::Create.create_from_parsed`, `Document::Update.call`, `Document::Delete.call`, and `Document::Action.call` — each drains only its own context's queue, and only after its operation succeeds, so notifications are never applied for a failed operation.

## Lua producer — `notification.send`

Registered on every `ScriptContext` that gets `document.*` (create, update, delete, action — see [`lua-engine.md`](lua-engine.md)). The helper validates its arguments and enqueues on the context's `Notification::Queue`; the owning flow drains the queue after its mutation persists. A malformed send raises a Lua error at send time, catchable with `pcall`. Uncaught, it fails the script and can prevent the rows from being created; the driver surfaces the unwind as a `422` refusal carrying the validation message with `code: "script"` — the same envelope a `ctx.error(msg)` call produces, never an opaque `500`. There is no insert and no transaction at send time: a successful send can never break or outlive the parent mutation.

```lua
-- notification.send(account_id, doc_ref, kind, title, [options])
--
--   account_id  string  The bare iam.Account id (or qualified
--                       "iam.Account.<id>", stripped defensively).
--   doc_ref     string  "{domain}.{Doctype}.{id}" — the document the
--                       notification is about. nil means "the document
--                       being mutated by the current hook", resolved at
--                       drain time — including from a create hook, where
--                       the generated document id does not exist yet.
--   kind        string  Free-form discriminator.
--   title       string  One-line summary.
--   options     table   Optional: icon, body, data (table), actions (array).
--
-- Each action descriptor: { key = "approve", label = "Approve",
--   variant = "primary", confirm = "Approve this request?" }
--
-- Returns true. Raises a Lua error on malformed input.
local ok, sent = pcall(
  notification.send,
  ctx.root.owner_id,               -- account_id (recipient)
  nil,                             -- doc_ref: nil = this document
  "leave_approved",                -- kind
  "Your leave request was approved",
  {
    icon = "check",
    body = "Approved by " .. tostring(ctx.actor_id),
    data = { previous_status = "pending" },
    actions = {
      { key = "reopen", label = "Reopen", variant = "primary" }
    }
  }
)
```

A bare `doc_ref` without the `domain.Doctype` prefix is rejected at send time, so the producer is explicit about all three coordinates. An explicit qualified string lets a producer point at a different document (e.g. a comment notification pointing at its parent conversation). The notification id is not exposed — notifications are not referenced from the document system.

## Producer — `comment_mention` (every longtext field)

Mentions are engine-agnostic and live in `src/document/mention.cr` (`Document::Mention`), not in Lua. The write pipeline calls the module directly, so every doctype with a `longtext` field notifies its mentions — comments, tickets, notes — through the UI, the REST API, the agent tools, and automation alike. The `core.Comment` hook no longer scans for mentions; it keeps the author and thread rules only.

- **Scan:** every `urn:facet:iam.Account.` URN in any `longtext` field of the stored document (link and bare forms), deduped. Account ids are the account's email, lowercased (named-id create), so the scan accepts the practical email charset (`@ . _ + -` beside the alphanumerics) and trims a trailing `.` or `-` — bare-form sentence punctuation no real id ends with. The scan is a heuristic; the enqueue-time account existence check is the validator, and an overrun fails there, contained. The author is skipped; system contexts never notify.
- **Create** notifies every mention. **Update** notifies net-new ids only, on a real text change per field — a mention kept through an edit stays silent; a removed and re-added one notifies again (the diff is per field, so a field the patch did not touch contributes nothing).
- **Title:** `<actor label> mentioned you[ on <host label>]` — the actor label from the caller's `iam.Account` (`name`, falling back to the stored `display_name`), the host label from the first non-empty conventional name field of the mutated document. Both clipped to 80 chars.
- **Routing:** `doc_ref = nil`, so the notification points at the document being mutated; `kind = "comment_mention"`, `icon = "at-sign"`.
- **Origin:** a notification records **whether an app wrote it**, not which surface the writer used. The `app_id` column names the `app.App` behind an app token or app-owned API key; `NULL` means Facet itself (a browser session, MCP, a personal API key, or an internal write). An app write also stages `data.origin` (`{app_id, app_name}`) for the frontend chip. The column is indexed, so `List.list(..., app_id: "<id>")` and `GET /Api/notifications?app=<id>` list one app's notifications.
- **Read gate:** a mentioned account that cannot read the document gets nothing, so a mention never discloses it. On an update the row is live and the recipient's read gate runs before the enqueue. On a create the row is not visible yet, so the producer marks the pending entry and the queue drain runs the same gate once the row exists (`Mention.drain_gate`); a refusal drops the notification.

Degradation is total, by design: every label lookup and every enqueue is guarded, so a failed label lookup degrades the title (the suffix drops; a failed actor lookup yields "Someone mentioned you") and a failed send drops that one notification — neither can fail the document write. An unknown recipient account fails the enqueue check, is contained the same way, and logs.

Specs: `spec/doctype/comment_mentions_spec.cr` (create/update/author-skip/degrade matrix on `core.Comment`) and `spec/document/mention_spec.cr` (the producer on an arbitrary doctype, plus the scan).

## Event emission

Every successful insert publishes a `notified` event through `Event::Publisher`
(fiber-local enqueue; the owning flow flushes after its transaction commits, so
a rollback discards the event). The event rides the **source document's stream**
(`FACET:RESOURCE:{domain}:{doc_type}`), so it is ordered with that document's
other events. The event name lives in `Event::NOTIFIED`.

- **Content:** `{"id": "<source doc id>", "notification": {...}}`. The
  `notification` object carries `notification_id`, `account_id`, `domain`,
  `doc_type`, `doc_id`, `kind`, `icon` (null when absent), `title`, `body`,
  `data`, `actions`, and `created_at` (UTC RFC-3339).
- **Headers:** `domain`, `doc_type`, `actioner_id = "system"`. There is no
  `mutation_id` — a notification is not a mutation.
- **Fanout:** only `fanout:notifications:{account_id}`. The document fanout
  channel never receives the event, because a notification is private to its
  recipient and every watcher of the document listens on that channel.

### Webhook delivery

A webhook on the source doctype fires on `notified` only when its `events`
list names it explicitly. A match-all webhook (`events` absent) never fires
for it. The six-step `AuthCheck` authorizes against the source document — the
notification is about that document, so "the bound role can read it" is the
gate. See [`webhook.md`](webhook.md).

### WebSocket delivery

The recipient's UI subscribes once with the self-subscription path
`/notifications`. The channel is derived from the JWT subject — the path never
names an account, so a client can only reach its own channel. App-scoped
principals (app tokens, app-owned API keys) are refused the subscription —
the feed sits outside the app grant — with the standard non-disclosing error
frame. The frame shape matches document events, with `event: "notified"`. See
[`websocket.md`](websocket.md).

## HTTP routes

All under `/Api/notifications`, authenticated via the JWT `sub` claim. The SQL `WHERE account_id = $1` is the isolation boundary — there is no RBAC enforcer on read/mark-read routes (decision 6). POST routes require the `X-Requested-With` header (CSRF defense, decision 14); GET routes do not. Timestamps are serialized as UTC RFC-3339. The list envelope exposes `meta.count`, `meta.more`, and `meta.next_page` with the meanings above.

| Method | Path | Handler | Notes |
|---|---|---|---|
| `GET` | `/Api/notifications` | `Notification::List.list` | `?unread=true&kind=...&app=<app id>&page=1&per_page=20` |
| `GET` | `/Api/notifications/unread_count` | `Notification::List.unread_count` | `{"count": N}`; `?app=<app id>` narrows to one app |
| `POST` | `/Api/notifications/:id/read` | `Notification::MarkRead.mark_read` | `{"id": ..., "read_at": ...}`; 404 on unknown/not-owned id |
| `POST` | `/Api/notifications/read_all` | `Notification::MarkRead.mark_all_read` | `{"marked": N}` |
| `POST` | `/Api/notifications/:id/actions/:key` | `Notification::InvokeAction.invoke_action` | Body is the optional argument object; 200 on success, 403 on RBAC denial, 409 when the notification already fired an action, 422 on unknown key, 404 on unknown/not-owned notification |

## Email channel

Notifications can also be emailed. The channel is opt-out at the account level through the `notifications.email` preference (see [`settings.md`](settings.md)):

| Mode | Behaviour |
|---|---|
| `digest` (default) | One email per hour listing the recipient's unread notifications. |
| `instant` | One email per notification, sent after `notifications.email.instant_delay_s` unless the recipient reads it in-app first. |
| `off` | No notification email. |

The mode is read at **send time**, not at notification-create time, so a mode change affects every pending row from the next job or sweep run. The in-app setting (`notifications.in_app`) is independent.

### Recipient gate

A row is emailed only when the recipient is an `active`, non-service account with a non-blank `email`, and the instance-wide switch `notifications.email.enabled` is on. A row failing the gate is marked `skipped` and never retried.

### Timing and the at-most-once rule

- **Instant:** `Send.send` enqueues a `notification_email` job on the notification's own transaction when the recipient's mode is `instant`; a rolled-back mutation leaves neither the row nor the job. The job fires after `instant_delay_s`.
- **Digest:** the hourly `Cron::NotificationEmailDigest` sweep cleans up unclaimable rows, then fans out one `notification_digest` job per account with a backlog. Account selection uses ordered keyset batches with one cutoff and one stale-instant threshold for the whole pass. The cron never sends email itself — SMTP stays off the cron fiber.
- **At-most-once.** Each job claims its rows with a conditional `UPDATE … WHERE email_state IS NULL AND read_at IS NULL … RETURNING`, committed before delivery. Two jobs racing the same row serialize on the row lock; the loser's `RETURNING` is empty and it succeeds as a no-op. "Send time" means the claim instant, not the SMTP handshake. A crash between claim and send loses that email — accepted, and the next hourly run is the reconciliation path (no dead-letter queue).
- **Bounded digest claim.** One random token marks every row in a digest claim. The claim returns only the newest `digest_max_items` full rows and the scalar total for all claimed rows. Delivery clears the token; failure releases only that token's rows, and an ineligible recipient skips only that token's rows. The overflow text uses the scalar total, so rows beyond the rendered cap still reach `sent`.

A row older than `notifications.email.max_age_hours` is never emailed, so a mail outage or a mode flip never dumps days of history. The sweep's safety net also claims `instant`-mode rows older than `instant_delay_s + 1h` (an instant job that died), sending them as a digest.

### Content

- **Digest:** subject `N new notifications on Facet` (the title itself when N = 1); up to `digest_max_items` items, newest first, each with title, a ~200-char plain-text excerpt, the source doctype label, a relative time, and a link to the document. Over the cap, an "and K more" line links to the app home.
- **Instant:** subject is the notification title; the full body, the document link, and the settings footer.
- Action descriptors are **not** rendered — they are one-shot, RBAC-checked POSTs, and a GET from a mail client is a CSRF/prefetch hazard. The email links the document; the user acts from the app.
- Every interpolated field is HTML-escaped in the `html.ecr` templates (`HTML.escape`) — titles and bodies are user- or Lua-authored. The `List-Unsubscribe` header points at `{scheme_base_url}/Settings#notifications`.
- Emails are English or French per the recipient's `core.language`; an unknown code falls back to English.

### Configuration

`notifications.email.*` in `config.{env}.yml` (see [`config.md`](config.md)): `enabled`, `digest_cron`, `digest_min_age_s`, `digest_max_items`, `instant_delay_s`, `max_age_hours`. With `enabled: false`, `Send` enqueues nothing and the sweep marks every pending row `skipped`, so no backlog builds.

## Specs

- `spec/notifications/queue_spec.cr` — enqueue validation (blank/oversized fields, reserved keys, malformed `doc_ref`, unknown account) and drain semantics (FIFO order, `doc_ref = nil` resolution, log-and-drop isolation).
- `spec/notifications/send_spec.cr` — write-path validation, JSONB round-trip, reserved-key rejection, FK violation; the `notified` event (stream + account fanout only, payload shape, no `mutation_id`, no event on a failed insert).
- `spec/notifications/list_spec.cr` — ordering, released count flags, probe-based `next_page`, filters, ownership isolation, unread count.
- `spec/notifications/mark_read_spec.cr` — idempotent mark-one/mark-all semantics.
- `spec/notifications/invoke_action_spec.cr` — dispatch envelope, RBAC denial, ownership, dismissal.
- `spec/notifications/routes_spec.cr` — auth, CSRF, isolation, action route matrix.
- `spec/document/lua_notification_helpers_spec.cr` — the Lua producer: hook contexts, `doc_ref` resolution (including `doc_ref = nil` from a create hook), send-time rejection, notify-then-fail, ambient-transaction drain, and dispatch target.
- `spec/doctype/comment_mentions_spec.cr` — the `comment_mention` producer on `core.Comment`: create notifies every mention, update notifies net-new ids only, the author is skipped, system contexts stay silent, and the degradation paths (unknown account, unreadable actor label) never fail the comment.
- `spec/document/mention_spec.cr` — the producer is doctype-agnostic (a mention in any longtext field notifies) and the account-URN scan (link and bare forms, dedupe, trailing punctuation).
- `spec/notifications/email_channel_spec.cr` — the email channel: the `Send.send` hook (one instant job, none for digest/off, none on rollback, none when disabled), the instant job (sends, no-ops on read/handled/old, skips service accounts, releases on mode change), the digest job (items, single-row subject, bounded full rows with scalar overflow, token isolation, HTML escaping, claim race), and the hourly sweep (keyset per-account fan-out, stable cutoff, `digest_min_age`, skip rules, stale-instant safety net, disabled switch).

## Design decisions

Source comments and the `notifications` migration cite these plan decisions by number. The numbers are stable — do not renumber them.

- **Decision 6 — No RBAC enforcer on the read and mark-read routes.** The JWT `sub` claim selects the account, and the SQL `WHERE account_id = $1` is the isolation boundary — the same rule `account_settings` uses. `mark_read` is scoped by `account_id` and id, so an account cannot mark another account's notification.
- **Decision 7 — `account_id` carries no foreign key.** The store is a standalone side table; liveness is enforced at enqueue time (the `iam.Account` existence check), which is strictly stronger for producers than a cascade. An account that vanishes between enqueue and drain leaves an orphaned notification — harmless, unreadable, and pruned by no dedicated sweep today.
- **Decision 10 — Action execution dispatches through `Document::Action` under the recipient's RBAC context, with RBAC enforced at execute time.** A notification action is not a privilege escalation: the producer suggests an action, and the recipient fires it only when their own role permits it on the source doctype. A successful action marks the notification read and stamps `actioned_at`.
- **Decision 14 — POST routes require the `X-Requested-With` header; GET routes do not.** The routes are cookie-reachable and scoped only by the JWT subject, so the header check is the CSRF defense.