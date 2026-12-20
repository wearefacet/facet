# MB-08 — Close portable import resources on every exit

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/domain/portable/routes.cr:338-391` reads a bundle in `stage_import`.
  The method has no `ensure` that closes that bundle.
- `src/domain/portable/routes.cr:198-225` deletes the uploaded spool file in an outer `ensure`.
  That cleanup does not close the parsed bundle.
- `src/domain/portable/import_job.cr:89-95` deletes the job tempfile only after `apply_bundle` returns.
- `src/domain/portable/import_job.cr:168-203` reads and uses a bundle without an outer close `ensure`.
- `src/domain/portable/import_job.cr:212-225` closes the artifact IO but not a failed tempfile copy.
- `src/domain/portable/archive/bundle.cr:173-179` delegates cleanup to the document source.
- `src/domain/portable/archive/document_source.cr:244-249` removes scratch trees.
  `src/domain/portable/archive/document_source.cr:323-328` closes zip handles.

## Memory risk
- Early returns and exceptions can leave zip descriptors open.
- Failed imports can leave scratch directories and temporary files behind.
- Repeated failures can exhaust descriptors or disk space.

## Fix plan
1. Wrap each parsed bundle's full use in `begin ... ensure bundle.close`.
2. Add an outer `ensure` around job tempfile deletion in `ImportJob.execute`.
3. Delete a spool tempfile inside `spool_bundle` when its copy fails.
4. Keep the existing route upload cleanup and CLI bundle cleanup.
5. Keep `close` idempotent so nested cleanup remains safe.

## Acceptance tests
- Malformed archives, permission refusals, and document-carrying refusals leave no open bundle.
- An exception during `Import.call` still closes the bundle and deletes the job tempfile.
- A failed artifact copy removes its partial tempfile.
- Successful imports retain their current result and cleanup behavior.
- CLI import still closes its bundle exactly once or through idempotent cleanup.
- Repeated failed jobs do not increase open descriptors or scratch usage.
