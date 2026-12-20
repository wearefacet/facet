# MB-06 — Stream non-bulk portable document paths

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/domain/portable/import.cr:412-460` calls `bundle.documents.to_hash` for non-bulk import.
  It then iterates the retained arrays.
- `src/domain/portable/archive/document_source.cr:92-118` materializes one doctype or every doctype into arrays.
- `src/domain/publish_documents.cr:163-207` uses `query_all` to build every publish document array.
- `src/domain/portable/export.cr:88-110` stores all direct-export documents in a hash.
  `src/domain/portable/export.cr:409-432` loads each doctype with `query_all`.
- `src/domain/portable/cli.cr:64-70` selects `Export.stream` for CLI document exports.
- `src/domain/portable/cli.cr:139-155` selects bulk import and closes the bundle in `ensure`.
- `src/domain/portable/bulk_documents.cr:276-300` streams bulk rows in chunks.

## Memory risk
- Non-bulk import, publish, and direct export retain all document JSON trees.
- The retained bundle remains live while later processing runs.
- Large domains can exhaust heap before the writer or database finishes.

## Fix plan
1. Make non-bulk import consume `each_document` directly. Remove the `to_hash` detour.
2. Read publish and direct-export rows in keyset batches.
3. Write those rows to `Archive::StreamWriter` or another lazy document sink.
4. Preserve `Export.stream` and the CLI bulk streaming path as safeguards.
5. Apply the byte budgets from MB-10 to every new batch.

## Acceptance tests
- Import, publish, and export produce the same documents and ordering.
- Secret omission and reference rewriting keep their current results.
- A large domain does not retain the complete document set in memory.
- CLI streaming export and bulk import still pass their existing specs.
- Failure paths close writers, document sources, and database cursors.
