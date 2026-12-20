# MB-01 — Stream document import staging before row validation

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/import_export/staging.cr:35-64` builds the request body as a `String`.
  The existing byte cap limits that string, but the request is not spooled to disk.
- `src/import_export/staging.cr:92-104` parses the complete file and stages file and manifest artifacts from memory.
- `src/import_export/staging.cr:146-199` uses `CSV.parse` and `JSON.parse`.
  It also builds ID and supplied-flag arrays for every row.
- `src/import_export/import_job.cr:103-107` and `src/import_export/import_job.cr:164-207` read both artifacts back into complete strings and arrays.
- `src/import_export/import.cr:265-280` checks `max_import_rows` only after staging.
  `src/import_export/import.cr:319-379` later pulls rows from the buffered file string.
- `src/artifact/config.cr:54-60` sets the default upload cap to 50 MiB.

## Memory risk
- One import can hold several full-file representations during staging and job execution.
- The row cap rejects excess rows only after parsing and artifact writes.
- A large row can consume memory beyond what the row count suggests.

## Fix plan
1. Spool the request to a temporary file while enforcing the existing byte cap.
2. Parse CSV and JSON with pull readers. Count rows before artifact staging.
3. Reject an over-cap row count immediately. Preserve the existing error shape.
4. Use a disk-backed sequential manifest for new jobs. Keep a reader for existing JSON manifests.
5. Make the job consume file rows and manifest entries incrementally. Close all inputs in `ensure` blocks.

## Acceptance tests
- An over-row-cap file is refused before artifact creation and row decode.
- An over-byte-cap file is refused without building a full request `String`.
- CSV and JSON imports preserve IDs, supplied flags, and row error numbers.
- Existing queued JSON manifests remain readable.
- A rollback still writes zero documents and discards all pending events.
- Success and failure paths remove every temporary file.
