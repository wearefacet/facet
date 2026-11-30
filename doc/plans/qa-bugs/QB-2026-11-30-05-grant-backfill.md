# QB-2026-11-30-05 — A domain grant does not backfill the mirror rows

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H2Q66P34GK6D5KFR009V29SW`      |
| Title      | données miroir                                            |
| Status     | open → **verified** → **fixed** (doctype-wide backfill job) |
| Filed      | 2026-11-30                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Fixed      | 2026-11-30 — `Replication::Backfill` + `replication_backfill` job + `POST /Api/core/DocType/:id/backfill` + maintenance UI action. Mirror mode was declined; the repair pass re-pulls replicas of **existing** consumer rows. |
| Area       | backend — replication, domain grants                      |
| Severity   | 🟠 functional (the mirror data never appears)             |
| Reporter   | QA                                                        |

## Problem

The user made a new domain `quotes` that must copy the first name and last name
from `crm.Contact`. The user understood that this needs a domain grant between
CRM and Quotes. After the user activated the domain grant, the mirror rows
(`quotes.Contact`) were **not** filled. The user had to create each row by hand.

The user asks for the automatic loader to exist and be active by default. The
user sees no scenario where a domain grant is set for mirror rows and the mirror
rows must not be copied.

## Verified behaviour in the code

The claim is correct. Replication copies a source value on three paths only:

1. **Write-time pull** — `Replication::SyncPull` runs when a consumer document
   is **created**, or when its `via` reference field changes
   (`doc/backend/replication.md` → `SyncPull`). A source row that already exists
   does not create a consumer row.
2. **Async handler** — `Replication::Handler` reacts to a **source mutation**
   (`created`, `updated`, `deleted`, …). It propagates later source changes.
3. **New consumer group replay** — a new `cg:repl:{domain}` group starts at `0`
   and replays the **retained stream** (`doc/backend/replication.md:44-52`).
   This is the closest thing to a loader, and it is limited: it replays only
   events that are still in the stream (bounded by the stream trim point), and
   it replays **events**, not the current projection rows.

None of these paths runs at **grant activation**. `POST /Api/core/DomainGrant/:id/activate`
(`src/grants/routes.cr:26-28`, `transition` at lines 71-89) only flips the
`active` flag through `Document::Update.call`. It emits no backfill, and it
wakes no loader. The grants registry (`src/grants/registry.cr`) rebuilds on the
fanout, so a **later** source mutation starts to copy — but every existing
`crm.Contact` row stays unmirrored until someone touches it.

So the user's report is exact: after activation, `quotes.Contact` is empty, and
the user must create rows by hand.

The doc states the same gap: a consumer document must exist (with a `via`
value) before `SyncPull` copies anything. A grant activation does not create
consumer documents. There is no bulk backfill.

## Why the "loader by default" idea needs a design decision

The user's proposal is to always backfill on activation. That is a real product
decision, not a small patch. A backfill must answer:

- **What is the target doctype?** A grant covers a producer domain and a set of
  fields. The consumer doctype is defined by a `replicate` field on the consumer
  side. One grant can feed several consumer doctypes. The backfill must find
  every active consumer binding that names a source field the grant now covers.
- **Which rows to create?** A consumer document needs its own primary data plus
  the `via` reference. A bulk backfill cannot invent the consumer's other
  fields. Either the backfill creates **one consumer row per source row**
  (a mirror table — the user's `quotes.Contact` case), or it only fills the
  replica field on **existing** consumer rows (a join — a different need).
  These are two different features. The user describes the first.
- **Idempotency and volume.** A re-activation must not duplicate rows. A large
  producer domain must not block the activation request. The backfill should be
  a background job (a `Cron::*` worker or a queued task), not a synchronous
  step in the HTTP request.
- **Grant coverage gate.** `SyncPull` already re-checks `Grants::Registry.covers?`
  per field. The backfill must run the same gate so it copies only the fields
  the grant covers.
- **Delete and deactivate.** A deactivation must define what happens to the
  mirror rows (`keep` / `unset` already exists per field for source deletes;
  deactivation is a separate case).

## Way to fix

**Short term — document the behaviour.** `doc/backend/replication.md` and
`doc/backend/domain-grants.md` must state plainly: "A grant activation does not
copy existing source rows. Replication starts on the next source mutation, or
when a consumer document is created." The QA reporter reached the wrong
expectation because the docs and the UI do not say this. This is the minimum
and it is safe.

**The real fix — an activation backfill, as a separate feature.**

1. Add `Replication::Backfill` (new file `src/replication/backfill.cr`). Given a
   producer domain and the set of covered fields, it finds every active consumer
   binding (`Registry.bindings_for` across the consumer domains) whose
   `source_field` the grant covers.
2. Decide the mode with the user: **mirror** (create one consumer row per source
   row, with the `via` set) or **join** (fill the replica on existing consumer
   rows). The `quotes.Contact` case is mirror mode. Add a flag or a per-binding
   setting that chooses the mode; do not guess.
3. Run the backfill **as a background job** after `transition` commits, not
   inside the HTTP request. Enqueue a task on activation when the grant becomes
   active. Make it idempotent: skip a consumer row whose `via` already points at
   the source row.
4. Gate every copy with `Grants::Registry.covers?`, the same as `SyncPull`.
5. Define the deactivation behaviour and document it.

**Files:** `src/replication/backfill.cr` (new), `src/grants/routes.cr`
(enqueue on activation), `src/replication/registry.cr` (query helper),
`spec/replication/backfill_spec.cr` (new), `doc/backend/replication.md`,
`doc/backend/domain-grants.md`.

## Triage note

This issue is **verified** — the reported behaviour is correct and the gap is
real. It is **not** a small defect fix: the "loader by default" request needs
the mirror-vs-join decision before any code is written. Raise the decision to the
maintainer first, and ship the documentation fix in the meantime.

## Resolution (2026-11-30)

Maintainer decision: **no mirror mode.** Replication stays one way and the
backfill repairs existing consumer rows only.

Shipped:

- `Replication::Backfill.call(db, consumer_domain, consumer_doctype)` — re-pulls
every replicate field of every live document of one consumer doctype, under the
same fail-closed gates as the registry (source declared, not secret, grant
covers the tags). Writes one partial-patch `Document::Update` per stale row with
a `replication` cause; an in-sync row writes nothing.
- `Replication::BackfillJob` — kind `replication_backfill`, runs once with the
long lease.
- `POST /Api/core/DocType/:id/backfill` — maintenance enqueue; `422` when the
doctype declares no replicate field.
- Maintenance UI: a **Backfill replicas** action, disarmed when
`maintenance_status.replicated_fields` is `0`.

The remaining documentation gap is closed by the new `Replication::Backfill`
section in [`doc/backend/replication.md`](../backend/replication.md).
