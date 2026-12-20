# MB-10 — Add byte budgets to export and bulk-import batches

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/import_export/export.cr:40-42` sets a 500-row default batch size.
- `src/import_export/export.cr:287-313` and `src/import_export/export.cr:337-363` materialize rows up to that count.
  Neither keyset nor offset reads account for content bytes.
- `src/domain/portable/export.cr:135-138` sets a 1,000-row streaming batch size.
  `src/domain/portable/export.cr:243-269` loads each batch with `query_all`.
- `src/domain/portable/bulk_documents.cr:276-299` cuts chunks by row count only.
- `src/domain/portable/bulk_documents.cr:619-666` builds several arrays for every prepared row in a chunk.
- `src/domain/portable/cli.cr:293-300` checks that `--chunk-size` is positive.
  It sets no upper bound.

## Memory risk
- A row cap does not bound large `content` and `meta` values.
- Few large rows can fill a batch just as many small rows can.
- Prepared bulk chunks multiply row data across several arrays and SQL arguments.
- An operator can select an excessive CLI chunk size.

## Fix plan
1. Add a configured byte budget beside every export and import row cap.
2. Count content, metadata, and prepared argument bytes as each row arrives.
3. Flush before the next row crosses either budget.
4. Reject one row over a hard per-row limit with a named error.
5. Add upper bounds to CLI chunk rows and bytes.
6. Preserve keyset order, snapshot isolation, chunk commits, and resume behavior.

## Acceptance tests
- Many small rows stop at the row cap. Few large rows stop at the byte cap.
- A single over-limit row receives a clear refusal.
- Keyset and offset exports retain order without gaps or duplicates.
- Bulk chunks retain their commit and resume contracts.
- Zero, negative, and excessive CLI chunk sizes are refused.
- Batch memory stays bounded when row sizes vary.
