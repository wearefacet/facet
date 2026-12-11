# F02-N1 — JSON import colliding on a unique field leaks a raw Postgres constraint error

- **Severity:** medium (yellow)
- **Class:** contract breach (structured error contract)
- **Area:** backend — `src/import_export/`, `src/jobs/worker.cr`
- **Status:** FIXED (2026-12-11) — the import row path converts a unique-index violation (SQLSTATE 23505) to the structured row failure; the constraint maps to the field through the live definition, the `doctype_indexes` tracking row, then the catalog index definition. Triage: the pre-check misses a leftover managed index (a `dropped` tracking row after a failed `DROP INDEX` keeps the physical index while the definition no longer flags the field).

## Finding

A JSON import whose rows collide with existing documents on a `unique` field fails the job with the raw PostgreSQL message `duplicate key value violates unique constraint "idx_env_shop_91d2…"` and `"result": null`. The documented contract is not met: no row number, no field name, and an internal index name is exposed. A duplicate inside one batch and the CSV/UI path both answer correctly (`Row 2, field sku: must be unique…`).

## Observed vs expected

- Observed: re-import of the same 1001-row file → `{"status":"failed","error":"duplicate key value violates unique constraint \"idx_env_shop_91d2769b…\"","result":null}`.
- Expected per `doc/backend/import-export.md` (Routes table): "A failed import's `result` is `{row, field, message, details?}`".

## Source confirmation (the escape channel)

- `src/import_export/import.cr:170-215` — the row loop rescues only `Failure` and `MalformedInput`. A database error on a row propagates out of `Document::Import.call`.
- `src/import_export/import_job.cr:73-82` (comment) — a database error is a crash-class failure; it propagates to the worker.
- `src/jobs/worker.cr:424-436` — `run_handler` turns any uncaught exception into `Handler::Result.new(status: Failed, error: failure_message(e))`. `failure_message` keeps the raw exception message. `result` stays `nil` → the status route answers `result: null`. This is the observed answer, verbatim.
- The structured path exists and works for classified failures: `src/import_export/import.cr:403-416` (`row_failure` — first structured detail names the field) and `src/import_export/import_job.cr:105-119` (row-stamped `error`, `failure_json`).
- Id-less rows take the create path with fresh ids (`src/import_export/import.cr:344-380`), so a re-run of an id-less file inserts and can hit the managed unique index.

## Triage note (the open point)

The Crystal pre-check `Document::UniqueConstraint.check` (`src/document/create.cr:477-481`, wired through `validate_and_prepare_document` at line 258; `src/document/unique_constraint.cr:26-79`) queries stored rows for every field with the `unique` flag. A collision with a stored row should answer the structured 422 — as the within-batch and CSV cases do. The observed run escaped it. Candidates to check at triage:

- The live definition's `unique` flag and the managed index set disagree (the pre-check iterates `definition.fields` only — `unique_constraint.cr:38-39`; a leftover index from an earlier definition would fire with no pre-check).
- A stored-value encoding mismatch between the pre-check comparison (`content->>'field'`) and the index expression.

Confirm with the sweep evidence before the fix.

## Fix direction (not implemented)

Map a unique-index violation back to row + field (the index name is derivable from the field's `unique` declaration), or pre-check unique fields per row. Either way the raw `PG::Error` must not reach the status route.

## Evidence

- Full write-up: `F02-catalog-day/evidence/branch-0.2.7-2026-12-10/F02-N1-import-dup-raw-db-error.md` (QA workspace; not in this tree).
- Repro in the finding: import 1001 rows with unique skus (succeeds, created 1001); re-import the same file → raw duplicate-key error, `result: null`.
