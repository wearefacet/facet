# MB-31 — Bound digest backlog claims

**Severity:** Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `execute` claims before it applies `digest_max_items` at `src/notifications/digest_email_job.cr:47-59`.
- `claim` updates every eligible row and returns every body through `query_all` at `src/notifications/digest_email_job.cr:98-131`.
- Skip and failure paths build ID arrays from all claimed rows at `src/notifications/digest_email_job.cr:51-54` and `src/notifications/digest_email_job.cr:134-147`.
- Current specs require one email, an overflow count, and duplicate-job no-op behavior at `spec/notifications/email_channel_spec.cr:338-355` and `spec/notifications/email_channel_spec.cr:378-393`.

## Memory risk
- One account backlog creates one `Claimed` object per pending row. Each object includes the body.
- `claimed.first(max_items)` limits the email only. It does not limit the claim.
- Skip and release arrays add another unbounded ID collection.

## Fix plan
- Keep the one-job and one-account claim semantics.
- Add a unique digest claim token through an append-only migration.
- Stamp that token during the existing set-based claim update.
- Return only the newest `digest_max_items` full rows, the scalar claimed total, and the token.
- Release or skip rows by token. Remove the all-ID arrays.
- Preserve the overflow count and duplicate-job no-op behavior.

## Acceptance tests
- Create `digest_max_items + 1` rows. Assert at most `digest_max_items` full rows are materialized.
- Assert the scalar total includes the extra row and the email says `and 1 more`.
- Assert all claimed rows reach `sent` after delivery.
- Assert failure releases only rows with the job's token.
- Assert ineligible recipients skip only that token's rows.
- Retain the duplicate-job spec. Assert a second account token is isolated.
