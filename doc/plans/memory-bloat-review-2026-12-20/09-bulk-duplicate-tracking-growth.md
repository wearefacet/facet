# MB-09 — Move bulk duplicate tracking out of the Crystal heap

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/domain/portable/bulk_documents.cr:310-325` creates one `seen` hash of sets for Phase A.
- `src/domain/portable/bulk_documents.cr:325-350` streams every document through the complete validation pass.
- `src/domain/portable/bulk_documents.cr:359-391` adds each unique scalar hash to the set for its doctype and path.
- `src/domain/portable/bulk_documents.cr:276-300` already streams Phase B rows in chunks.
- `src/domain/portable/bulk_documents.cr:27-58` requires Phase A validation before any document write.

## Memory risk
- The sets retain one hash for every unique value on every unique path.
- Their lifetime covers the complete validation pass, not one chunk.
- Hash storage reduces entry size but does not bound set growth.
- The streaming document reader cannot bound total import memory while these sets grow.

## Fix plan
1. Replace the in-memory `seen` sets with a transaction-scoped temporary table.
2. Key the table by target doctype, unique path, and a lossless value hash.
3. Insert each value during validation. Map a conflict to the existing row refusal.
4. Drop the temporary table with the Phase A transaction.
5. Keep `each_document` streaming and leave Phase B chunk commits unchanged.

## Acceptance tests
- A duplicate in the final row is still refused during Phase A.
- Equal values in different doctypes or paths remain allowed.
- Null and non-scalar values keep their current duplicate behavior.
- A Phase A refusal still rolls back definitions and writes no documents.
- A large validation pass does not grow the Crystal heap with every unique value.
- Resume and Phase B failure behavior remain unchanged.
