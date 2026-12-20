# MB-12 — Paginate artifact prune and reconcile maintenance

**Severity:** Low
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/artifact/prune.cr:48-80` loads every eligible artifact ID with `query_all`.
- `src/artifact/prune.cr:135-155` retains that ID array while it processes every row.
- `src/artifact/reconcile.cr:28-33` builds a `Set` from every artifact path.
- `src/artifact/reconcile.cr:67-81` retains every orphan candidate and sorts the complete array.
- `src/artifact/prune.cr:16-23` defines the existing join-derived eligibility safeguards.
- `src/artifact/reconcile.cr:23-26` keeps the one-hour orphan age gate.

## Memory risk
- Prune memory grows with the complete eligible ID set.
- Reconcile memory grows with both database paths and storage candidates.
- Final candidate sorting retains another complete collection.
- Large maintenance runs can exhaust heap before deletion starts.

## Fix plan
1. Keyset-paginate eligible prune IDs in stable ID order.
2. Process one bounded prune batch at a time. Keep every eligibility predicate unchanged.
3. Store reconcile reference keys in an indexed temporary table or use batched lookups.
4. Stream storage objects and emit candidates in bounded batches.
5. Use external sorting only if the CLI must retain sorted output.

## Acceptance tests
- Prune selects the same IDs as the current eligibility query.
- Live owners, recent references, and the creation-time floor still protect artifacts.
- Reconcile still excludes referenced and recent objects.
- Dry-run mode performs no deletion.
- Large databases and buckets do not require complete ID or path sets in memory.
- Sorted output and failure behavior remain deterministic.
