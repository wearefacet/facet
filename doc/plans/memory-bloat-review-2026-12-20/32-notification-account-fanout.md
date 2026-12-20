# MB-32 — Batch notification account fan-out

**Severity:** Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- Cleanup already uses bounded batches of 1,000 IDs at `src/cron/notification_email_digest.cr:40-42` and `src/cron/notification_email_digest.cr:54-60`.
- `enqueue_digests` materializes an account array before it inserts jobs at `src/cron/notification_email_digest.cr:104-126`.
- `select_accounts` uses `query_all` with no key, order, or limit at `src/cron/notification_email_digest.cr:129-152`.
- The pass inserts one job per selected account at `src/cron/notification_email_digest.cr:114-125`.

## Memory risk
- One cron pass holds every matching account ID before it starts enqueueing.
- A large matching population also creates a large job burst in one pass.
- The job inserts are individual calls. The plan does not claim a second all-job object array.

## Fix plan
- Select account IDs in deterministic keyset batches.
- Add `account_id > cursor`, `GROUP BY account_id`, `ORDER BY account_id`, and a batch limit.
- Enqueue the current batch before reading the next batch.
- Keep only the current batch and the last account ID.
- Use the same `cutoff` and `stale_instant` values for every batch.
- Stop after a short batch. Preserve the existing claim-based duplicate protection.

## Acceptance tests
- Create `BATCH_SIZE + 1` matching accounts. Assert exactly one job per account.
- Give accounts multiple qualifying rows. Assert batching does not duplicate jobs.
- Assert digest, instant, off, unread, and cutoff filters keep their current results.
- Assert account IDs at batch boundaries appear once and in order.
- Assert a pass with no matching accounts enqueues no jobs.
