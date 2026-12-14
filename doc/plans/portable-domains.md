# Brief — Bulk documents in portable-domain import/export (branch `0.2.7`)

Status: **implemented — shipped in `0.2.7`.** The JSONL shards, the zip caps, the two-phase bulk import, and migration `0017_bulk_projection_columns.sql` are in the tree; see [`../backend/portable-domains.md`](../backend/portable-domains.md).

## Goal

Make `facet domain:export --with-documents` and `facet domain:import` work on domains with **1M documents (target), 10M (stretch)** without running out of memory, without one transaction pinning hours of WAL and locks, and without the zip container breaking at 65,535 entries.

Stay inside the existing guarantees: every row still passes the schema, authoring, secret and unique gates; a mutation row is written for every document; `actioner_id = "system:import"`; the change is fully covered by specs; migrations are append-only.

## Read first

- `doc/backend/portable-domains.md`: Atomicity, Document data, Idempotency, Container handling, Batch semantics
- `doc/backend/import-export.md`: the CSV/JSON document import/export. Its export **already streams** (keyset, `REPEATABLE READ, READ ONLY`), and its import already maps SQLSTATE 23505 back to a field. Reuse both patterns; do not reinvent them.
- `src/domain/portable/import.cr` (`import_documents`, `create_document`, `document_exists?`), `src/domain/portable/export.cr` (`fetch_documents`), `src/domain/portable/archive/{reader,writer,bundle}.cr`, `src/domain/portable/cli.cr`
- `src/document/unique_constraint.cr`, `src/index/{planner,naming}.cr`, `src/mutation/client.cr`, `src/document/projection_gucs.cr`, `src/document/coalesce.cr` (the `harness.bypass_projection_triggers` precedent)
- `db/migrations/0001_document_store.sql`: `upsert_projection_from_mutation` and `projection_from_create`

## Facts from the previous study: verified, corrected, missing

The earlier study is mostly right. Build on it, but correct the points below. Re-verify anything marked *verify*.

1. **Memory.** Confirmed. `Archive.read` parses every document into `Bundle.documents`. Zip/tar extract the full tree to scratch. Export loads every row into RAM.
2. **Unique check is NOT "no index → O(N²)".** `Index::Planner` emits a partial `unique_btree` on exactly `content->>'field'` `WHERE domain = '<lit>' AND doc_type = '<lit>' AND deleted_at IS NULL`, and the CLI syncs indexes synchronously before documents land. The probe in `UniqueConstraint.check` binds domain and doc_type as **parameters**. A *custom* plan matches the partial index; a *generic* plan cannot, because the predicate holds literals. *Verify*, before you change anything, how crystal-pg prepares statements and what plan the probe gets after many executions (`auto_explain` or `EXPLAIN (ANALYZE)` through the same driver path, plus a 100k-row timing). Whatever the result, the unique index is the real enforcer. The bulk path can drop the per-row probe and rely on 23505, with the field mapping `Document::Import` already has. Duplicates inside the bundle are caught in Phase A (below) with an in-memory set per unique field.
3. **`import_documents` is shared.** `Domain::Publish` (`publish_documents.cr`), `Package::Install` and `Package::Upgrade` (seed rows) all call it, and all of them need all-or-nothing. **Do not change its semantics.** The bulk path is a new code path, used only by the CLI `--with-documents` import.
4. **Export has no snapshot.** `Portable::Export` reads each doctype in a separate statement, outside any transaction. On a live instance a bundle can hold references to rows that the next doctype read no longer sees. Wrap the whole export in one `REPEATABLE READ, READ ONLY` transaction and stream each doctype with an id keyset, as `Document::Export` does.
5. **`Domain::Drop` is not a rollback.** It tears down projections but leaves the domain's mutations in the append-only log. "Compensate a failed fresh import by dropping the domain" therefore leaves up to N orphan mutation rows. That is acceptable only if it is documented. Do not call it all-or-nothing.
6. **Zip.** Confirmed by probe: stdlib `Compress::Zip::Writer` raises `OverflowError` at entry 65,536 *after* writing the local headers, which leaves a corrupt file. There is no zip64, so a >4 GiB archive is also out of reach.
7. **A set-based write path exists in principle.** `harness.bypass_projection_triggers` is already used by compaction and coalescing. The trigger reads display_name/search/links from **session GUCs**, so they cannot vary per row inside one multi-row INSERT. That coupling is the real blocker to batching, not the INSERT itself.

## Design

### Step 0 — Benchmark harness (do this first, keep it in the repo)

`scripts/bench-portable-documents` (or a tagged spec) seeds one domain with three doctypes: one `unique` string field, one `reference` field used in `display_name`, and one `member_of` child. It exports and imports N documents (N = 10k, 100k, 1M) and reports wall time, rows/s, peak RSS of the CLI process, and peak transaction duration. Record a baseline before Step 1. Every later step reports against it in its PR description.

### Step 1 — Fail loud on the zip cap (small, ship immediately)

The zip writer counts entries before it writes the first byte. Above 65,535 entries, or when the estimated size is above 4 GiB, it refuses with a clear error that names tar.gz. No file is left on disk. Also clean up a partially written `.zip` on any writer exception. Add a spec that proves the refusal, using a small injected cap.

### Step 2 — Streaming read and write (no format change, no semantics change)

- Add a `DocumentSource` abstraction: `each_doctype` → `each_document(qualified) { |DocumentEntry| }`. It has a directory implementation (`Dir.each_child`, no glob array) and a zip implementation (per-entry random access through `Compress::Zip::File`, no scratch extraction). Tarball keeps extract-to-scratch, then uses the directory implementation. `Bundle` keeps the definitions eager (they are small) and drops `documents : Hash`. Callers that need the hash (publish, package install) materialize it through a helper, so their code is unchanged.
- Export streams: snapshot transaction (fact 4), keyset per doctype, and each row goes to the writer as soon as it is read. `omit_secrets` stripping happens per row.
- Target: CLI peak RSS independent of N. Assert below 300 MB at 1M rows in the bench.

### Step 3 — JSONL document shards (additive, `format_version` stays `2`)

- Layout: `documents/{qualified}/{NNNNN}.jsonl`, one `{"id","content","meta"}` object per line, ordered by id, with at most 10,000 lines per shard. Definitions stay YAML.
- **No format bump.** This is an additive layout change, like the `role_templates/` section was. `FORMAT_VERSION` stays `2`. The reader decides per doctype directory by file extension: `*.jsonl` means shards, `*.yml` (or `*.json` in v1) means one file per document. A directory that holds both kinds is refused with `Archive::Error` naming the directory. The per-file YAML layout stays readable forever.
- The writer always emits JSONL shards when documents are present.
- **Known limitation, to document in Format history:** a reader older than this change looks only for `*.yml` under `documents/`, so it silently imports **zero documents** from a sharded bundle. This is acceptable because documents travel only through the CLI (HTTP refuses them), and the operator runs the same Facet version on both sides. State the minimum Facet version for sharded documents in `portable-domains.md`.
- Convert `data/fixtures/*/documents/` to JSONL once (88 files today). JSONL with one document per line diffs cleanly.
- Result: entry count is O(doctypes × shards), so the zip cap and the scratch-inode explosion stop mattering, and streaming becomes a line reader.

### Step 4 — Two-phase bulk import (fresh branch only)

New module `Domain::Portable::BulkDocuments`. It is used by `Import.call` only when the CLI passes `--with-documents` data **and** the target domain is fresh.

**Phase A — validate, no document writes, streaming.** One transaction applies the definitions (the existing fresh-branch path: domain, doctypes, views, role templates, indexes), then streams every bundled row through: rewrite (`--into`), defaults/normalize/`Document::Validation` (as `validate_document_schema!`), authoring gate, secret-leaf *shape* check, and in-bundle duplicate detection per unique field, using an in-memory set of value hashes (8 bytes per value per unique field, which is acceptable at 10M). Phase A writes no document. The first refusal rolls back the whole transaction, definitions included, with the same error shape as today: file, line number, field, `details`. A refusal here is therefore truly all-or-nothing. The transaction commits only once every row has passed.

**Phase B — write in chunks.** Commit every `--chunk-size` rows (default 5,000) through a `create_document` variant that:
- skips `document_exists?` (fresh domain: nothing can exist; resume handles the rest, below);
- skips the per-row unique probe and maps 23505 to `{file, line, field}`;
- folds `ProjectionGucs.set_all` and the `INSERT ... RETURNING` into a single round trip (one statement that calls `set_config` three times and then inserts);
- keeps `Replication::SyncPull` (replica values) and adoption (`Secrets::Adoption`).

Target: ≥ 3,000 rows/s on the bench machine (≈1 h for 10M, ≈6 min for 1M). If the bench shows round trips still dominate, go to Step 5. Do not micro-optimise further inside Step 4.

**Failure in Phase B** (a 23505 race, a DB error, a crash): the domain stays, with the rows committed so far. The CLI prints the last committed row and exits non-zero. `domain:import --resume` re-runs: Phase A again, then Phase B skips existing ids one chunk at a time (one `SELECT id ... WHERE id = ANY($1)` per chunk, not per row). `--drop-on-failure` calls `Domain::Drop` instead and documents the mutation residue (fact 5).

**Events.** Per-document creates enqueue no events today. Keep it that way. The post-commit display_name/search backfill runs once at the end, set-based, as today.

**Merge branch and every other caller.** Unchanged: one transaction, existing per-row path. Add a cap on documents in a merge import, aligned with `import_export.max_import_rows` (default 100k), that refuses with a message pointing to a fresh import.

### Step 5 — Optional: set-based ingest (only if Step 4 misses its target)

Append-only migration: `mutations` gains nullable `projection_search`, `projection_links`, `projection_display_name` (or a jsonb key, your call; justify it). `projection_from_create` prefers `NEW.*` values when they are non-null and falls back to the GUCs, so existing writers are untouched. The bulk writer then does `COPY` into a temp staging table and one `INSERT INTO mutations SELECT ...` per chunk. A spec proves byte-identical projections between the per-row path and the COPY path for the bench doctypes. Do not use `bypass_projection_triggers` to write projections directly: it would duplicate the trigger's projection logic.

## Non-goals

- zip64 or a third-party zip shard.
- Documents over HTTP (definition-only stays a security rule).
- Upsert of documents on merge (idempotent skip stays the rule).
- Changing `Document::Import` (CSV/JSON). Leave a `# NOTE` where it could adopt `BulkDocuments` later.

## Docs to update

`portable-domains.md`: Bundle layout (JSONL shards), Format history (additive change, minimum version, the older-reader limitation), Atomicity (two phases, chunked fresh import, the mutation residue), Idempotency (`--resume`), CLI flags (`--chunk-size`, `--resume`, `--drop-on-failure`), Container handling (zip refusal, tar.gz recommended for documents), Export (snapshot). Also `shared/fixtures.md` and `cli.md`.

## Acceptance

- The bench numbers for 100k and 1M, before and after each step, are in the PR descriptions.
- Specs: v1, v2 per-file and v2 sharded bundles all import. A doctype directory mixing `.yml` and `.jsonl` is refused. A sharded round trip is lossless (content, meta, ids, `--into` rewrite, `omit_secrets`). A Phase A refusal writes nothing. A Phase B failure plus `--resume` gives the same end state as a clean run. A 23505 maps to the correct field and line. Zip refusal above the cap leaves no file. Publish, package install and upgrade specs pass unchanged.
- `make check` and `make test` are green.

## Order of PRs

1 → 0 → 2 → 3 → 4 → (5 only if needed). Each PR is independently shippable.
