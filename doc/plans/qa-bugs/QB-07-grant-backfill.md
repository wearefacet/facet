# QB-07 — données miroir (grant backfill / mirror rows)

- **Issue:** `06H2Q66P34GK6D5KFR009V29SW`
- **Status:** FIXED — auto-backfill on activation (option 1, config-flagged)
- **Severity:** medium (data)
- **Verified against:** HEAD `a5bf798`, branch `0.2.5`; fix landed on the current branch

## Reported problem

A `quotes` domain reproduces name/first-name from `crm.Contact`. After the domain grant is activated,
mirror records are **not** pulled automatically — they must be created by hand. The reporter argues
the automatic loader should be present and active by default: there is no scenario where one sets up
a grant for mirror records without needing them.

## Verification

Commit `c4df29f` added a **manual** backfill:

- `src/replication/backfill.cr` and `src/replication/backfill_job.cr` — the `replication_backfill`
  job.
- `src/doctype/maintenance_routes.cr` — `POST /Api/core/DocType/:id/backfill` enqueues it.
- `frontend/src/lib/components/features/platform/MaintenancePanel.svelte` — a maintenance button.

The grant-activation path does **not** enqueue it. `src/grants/routes.cr` `transition` only sets
`active: true` through a plain `Document::Update`; it runs no replication and no backfill. A grep for
`BackfillJob` / `replication_backfill` finds only the maintenance route, the job registration in
`src/main.cr`, and the backfill source — nothing on the grant or publish path.

So the user still has to run the backfill from the maintenance panel after activating a grant. The
reporter's requested behaviour (auto-backfill on activation) is not implemented.

## Assessment

A backfill capability exists, but it is manual. The issue asked for it to be automatic. Partial.

## Next action — decide before implementing

Auto-backfill on grant activation is a **behaviour change with cost** (it can enqueue a job that
scans a whole doctype). Raise the decision with the user first:

1. **Auto-enqueue on activation (what the reporter asked).** In `src/grants/routes.cr`
   `transition`, after a successful `activate`, enqueue one `replication_backfill` job per consumer
   doctype that has a `replicate` edge sourced from the producer. Needs the requester identity for
   the job row; the route already has `auth_ctx`.
2. **Auto-enqueue on first grant acceptance only** (not on every toggle), to avoid re-running on
   deactivate/reactivate churn.
3. **Keep manual**, and instead surface a one-click "backfill now" prompt on the grant row when a
   newly activated grant has empty mirrors. Least surprising, no hidden long job.

Recommendation: option 3 for this release (cheap, visible), and option 1 behind a config flag if
the team wants it default-on. Either way, the `backfill` job is idempotent, so a re-run is safe.

## Resolution (option 1, default-on)

Implemented as option 1 with the safeguards the assessment listed:

- `src/replication/activation_backfill.cr` — `Replication::ActivationBackfill.enqueue` scans the
  consumer domain's `core.DocType` rows (`fetch_uncached`) for doctypes whose `replicate` field's
  `via` targets the producer, and inserts one `replication_backfill` job per doctype. A doctype that
  already carries a `pending`/`running` backfill row is skipped.
- `src/grants/routes.cr` — the `activate` route calls it in the same transaction as the `active`
  flag flip. `deactivate` queues nothing.
- `src/grants/publish_tickets.cr` — a publish that files or merges a ticket **active** (D11) also
  queues it, so a self-accepted publish does not ship empty mirrors.
- `src/replication/backfill_job.cr` — `max_concurrent: 1`: a backfill holds a worker slot for its
  whole scan, so one run at a time is enough.
- `jobs.auto_backfill_on_grant` (default `true`) turns the automatic enqueue off.

The backfill is idempotent and convergent: a re-run costs one scan and writes only the rows still
stale. It runs sequentially (`Backfill` streams through a 100-row channel with two workers; the job
kind caps itself at one run), so it does not block the worker loop and its memory stays bounded.

Specs: `spec/replication/activation_backfill_spec.cr`, plus the activation and publish cases in
`spec/grants/create_spec.cr` and `spec/grants/publish_tickets_spec.cr`.
