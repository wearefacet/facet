# MB-11 — Stream artifact metadata queries and stop at the first match

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/artifact/store.cr:113-129` loads every live dedup candidate with `query_all`.
- `src/artifact/store.cr:131-145` loads every owner row for an artifact.
- `db/migrations/0003_artifacts.sql:20-24` describes owner rows as append-only provenance.
- `src/artifact/access.cr:49-65` loads all owners before `any?` can stop at a readable owner.
- `src/artifact/uploader.cr:826-831` loads all dedup candidates before `find` selects one.
- `src/artifact/refs.cr:81-89` applies the result limit after obtaining reference pairs.
- `src/artifact/refs.cr:98-120` loads every distinct reference pair with `query_all`.

## Memory risk
- Deduplication retains all candidates for one hash.
- Access and grant checks retain the complete owner history.
- Candidate access checks can repeat that owner allocation for each candidate.
- The reference result limit does not bound the pair query.

## Fix plan
1. Replace these `query_all` calls with keyset pages or cursor-based iterators.
2. Stop dedup at the first readable candidate in the existing order.
3. Stop access and grant owner walks at the first usable owner.
4. Update all owner-row callers, including grant selection, to use the iterator.
5. Page reference pairs and stop when the item limit is reached.

## Acceptance tests
- The first readable dedup candidate is reused without loading later candidates.
- A denied candidate followed by a readable candidate preserves the reuse decision.
- Access and grant checks stop at the first permitted owner.
- Reference ordering, permissions, `limit`, and `capped` results remain correct.
- Large candidate, owner, and pair sets keep bounded live row arrays.
- Empty and denied results retain their current responses.
