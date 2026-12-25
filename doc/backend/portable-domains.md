# Portable Domains

**Files:** `src/domain/portable.cr`, `src/domain/portable/archive.cr` (require root), `src/domain/portable/archive/` (`bundle.cr`, `writer.cr`, `reader.cr`, `document_source.cr`, `stream_writer.cr`, `yaml_encode.cr`, `limits.cr`, `limited_io.cr`, `expansion_budget.cr`, `tar_preflight.cr`, `zip_preflight.cr`), `src/domain/portable/export.cr`, `src/domain/portable/secret_stripper.cr`, `src/domain/portable/import.cr`, `src/domain/portable/bulk_documents.cr`, `src/domain/portable/cli.cr`, `src/util/yaml_json.cr`, `src/main.cr`

A portable-domain bundle is a self-contained snapshot of a domain's **definition** — the `core.Domain` document, every `core.DocType` definition in that domain, every owned `core.DocumentView`, every **general** `core.CollectionView`, and every `iam.RoleTemplate` whose permission lines govern the source domain. It is the interchange format for moving a domain's schema between Facet instances (e.g. staging → production, or vendoring a domain definition out of a repo).

An opt-in `--with-documents` mode additionally captures every non-deleted document of every user doctype in the source domain. Document data is opt-in by design so the default export stays a definition-only interchange; a domain bundle with documents is the interchange format the dev fixtures move under (see *Document data* below).

The bundle is a directory tree, a `.zip` archive, or a `.tar.gz`. The reader and writer auto-detect the form by the path extension and the file's magic bytes. The service layer (`Export`, `Import`, `Archive`) is DB- and filesystem-only — the CLI and the HTTP routes both sit on top of it.

Document **data** (live projections) and personal collection views are **not portable** by default — they are user data, not definition. Export accepts `with_documents: true` (CLI `--with-documents`) to opt in to carrying every non-deleted document of every user doctype in the source domain; the bundle then carries a `documents/` section. The `core` domain is never captured as documents — definition doctypes (`core.Domain`, `core.DocType`, `core.DocumentView`, `core.CollectionView`) are already carried as definition entries.

---

## Bundle layout

```
{domain}.facet-domain/
├── bundle.yml                       # format_version, source_domain, exported_at, facet_version
├── domain.yml                       # { content: …, meta: … } — core.Domain document
├── hooks/                           # only when the domain declares hooks
│   └── {i}-{hook_id}.lua            # one sidecar per hook script
├── doctypes/
│   ├── {QualifiedDoctype}.yml      # one entry per doctype in the source domain
│   └── {QualifiedDoctype}.lua      # sidecar for the doctype's lifecycle script
├── views/
│   └── {qualified-doctype}/
│       ├── document_views/
│       │   └── {kind}.yml
│       └── collection_views/
│       └── {slug}.yml
├── role_templates/                  # only when the export captured any
│   └── {name}.yml                    # { content: …, meta: … } — one iam.RoleTemplate row
└── documents/                       # only when the bundle was exported with --with-documents
    └── {qualified-doctype}/
        └── {NNNNN}.jsonl             # JSONL shard — one document object per line, at most 10,000 lines
```

Every definition entry file is YAML. Long scalar strings (notably a doctype's embedded Lua `script`) render as YAML block scalars or escaped literals, so a doctype definition is reviewable in place rather than as a single-line JSON blob. Definition scripts are **externalized**: a doctype's lifecycle `script` is written to a co-located `doctypes/{QualifiedDoctype}.lua` sidecar and referenced with `script: !read_file {QualifiedDoctype}.lua`; each domain hook's `script` is written to a `hooks/{i}-{hook_id}.lua` sidecar and referenced with `script: !read_file hooks/{i}-{hook_id}.lua`. The reader (`Util::YamlInclude`) expands these references back to the file contents on import, so the round-trip is lossless. Definition and view content stays inline — only definition scripts externalize. The `.tar.gz` form is a gzip of the directory tree; the `.zip` form carries the same tree as flat zip entries (pure stdlib — no external binary).

### Document shards

Documents do not travel as one file per document — a large domain would put millions of files in the tree, which breaks the zip entry cap and the export itself. They travel as **JSONL shards**: one `documents/{qualified-doctype}/{NNNNN}.jsonl` file per 10,000 documents (shard number starting at `00000`), one JSON object per line, lines ordered by document id:

```
{"id": "crm.Company.1", "content": { … }, "meta": { … }}
```

The shard layout is an additive change — `format_version` stays `2`. The reader decides per doctype directory by file extension: `*.jsonl` means shards; `*.yml` (or `*.json` on a v1 bundle) means the old one-file-per-document layout. A directory that holds both kinds is refused with an `Archive::Error` that names the directory. The writer always emits shards when documents are present. A document line carries the file and the 1-based line number with it, so a bad line refuses with `documents/{qualified}/00000.jsonl:line 42` — the same file-and-line contract the YAML entry reader holds.

### `bundle.yml`

Hand-rolled YAML (deterministic field order, no `---` document markers). String scalars are quoted only when ambiguous to a YAML parser (e.g. a value that looks like a number or a boolean), so the common case reads as bare values:

```yml
format_version: 2
source_domain: crm
exported_at: "2026-08-17T14:42:50Z"
facet_version: 0.1.0
```

| Field | Type | Notes |
|---|---|---|
| `format_version` | `integer` | Currently `2`. Bumped only on a breaking change to the on-disk layout. The reader still loads `format_version = 1` bundles (see *Format history* below). |
| `source_domain` | `string` | The domain name on the exporting instance. |
| `exported_at` | `string` | RFC-3339 UTC timestamp. |
| `facet_version` | `string` | Facet release that produced the bundle, read from `shard.yml`. An operator can tell at a glance which release produced a bundle. |

### Entry file shape

Each `*.yml` entry is the YAML mapping `content: … \n meta: …` so the import can reconstruct `meta.parent_id` for child doctypes and views without re-deriving it from the doctype tree.

```yml
---
content:
  color: '#2196F3'
  description: Customer relationship management — companies, contacts, deals, and activities.
meta: {}
```

### Format history

| Version | Layout | Notes |
|---|---|---|
| `1` | Entry files written as JSON (`domain.json`, `doctypes/*.json`, `views/.../*.json`, `documents/{Qualified}/{doc_id}.json` — one file per document). `bundle.yml`'s string fields were double-encoded via `String#to_json`. | Read by the current reader for backward compatibility — a v1 bundle on disk still loads, but a fresh export always emits v2. |
| `2` (current) | Entry files are YAML (`*.yml`). `bundle.yml` emits scalars via the hand-rolled formatter (no document markers, minimal quoting). | The reader dispatches the entry decoder by `format_version` (YAML for v2+, JSON for v1). |

Two additive changes kept `format_version` at `2`:

- The `role_templates/` section. A bundle without the directory reads as an empty template set, and a reader that predates the section does not read the directory at all, so bundles still exchange in both directions without a bump.
- The **JSONL document shards**. A reader older than the shard layout looks only for `*.yml` files under `documents/`, so it silently imports **zero documents** from a sharded bundle. This is accepted: documents travel only through the CLI (the HTTP surface refuses document bundles), and an operator runs the same Facet release on both sides. **Sharded documents need Facet 0.2.7 or later on the importing instance** — the release that introduced the layout.

The per-file YAML document layout stays readable forever — a doctype directory with `*.yml` entries imports as it always did.

---

## CLI

Two commands — both bypass RBAC (`AuthContext.system`), like every other CLI subcommand. Multiple domains are declared comma-separated (`a,b,c`) or whitespace-separated (`a b c`); both forms may be mixed.

```
facet domain:export <domain>[,domain,...] [--output PATH | --output-dir DIR] [--with-documents] [--omit-secrets]
facet domain:import <path>[,path,...] [--into <domain>[,domain,...]] [--merge]
                     [--chunk-size N] [--chunk-bytes N] [--resume] [--drop-on-failure]
```

| Flag | Applies to | Default | Notes |
|---|---|---|---|
| `--output PATH` | `export` | `./{domain}.facet-domain` | Single-domain shortcut. Rejects multiple domains. A path ending in `.tar.gz` / `.tgz` produces a tarball; `.zip` produces a zip archive (refused when the tree would pass the zip caps — see *Container handling*); any other path is a directory tree. Mutually exclusive with `--output-dir`. **A `--with-documents` export should write a tarball or a directory** — the zip caps bite at 65,535 files, and a sharded tree holds one shard file per 10,000 documents plus the definition entries. |
| `--output-dir DIR` | `export` | current directory | Fan-out for multi-domain exports: one bundle per domain, written to `DIR/{domain}.facet-domain`. The directory is created if absent. Mutually exclusive with `--output`. |
| `--with-documents` | `export` | off | Also captures every non-deleted document of every user doctype in the source domain. Definition doctypes (`core.*`) are never captured as documents — they are already carried as definition entries. The bundle then carries a `documents/` section. Applies to every domain in the batch. The export runs through `Export.stream`: one snapshot transaction, one incremental cursor per doctype, and each row written to its JSONL shard as soon as the database yields it — the CLI's memory stays flat at any row count. |
| `--omit-secrets` | `export` | off (markers are exported; values are not) | Exported documents carry secret markers, never secret slot values. This flag nulls every `secret` marker in the captured documents (`SecretStripper`, per row on the streaming path), so the bundle imports on an instance that does not hold the slots. **The secret state is lost: the fields import unset.** Without the flag, import verifies each marker against the target slot; a missing or incompatible slot refuses the import (see *Secret-leaf gate on bundled documents*). Applies to every domain in the batch. |
| `--into DOMAINS` | `import` | bundle's `source_domain` | Renames each bundle during import — orthogonal to `--merge`. Single value when one path is given; comma-separated list aligned with multiple paths when several bundles are imported at once (counts must align). A single `--into` value combined with multiple paths is rejected. |
| `--merge` | `import` | off | Allows importing onto an existing domain, subject to the version gate; creates the domain when it does not exist yet (same as the default fresh-create branch). Applies to every domain in the batch. Without `--merge`, the import refuses if any target domain already exists. |
| `--chunk-size N` | `import` | `5000` | Row cap per committed chunk of a document bulk import (the fresh `--with-documents` path). Values from 1 through 50,000 are accepted. Each chunk commits in its own transaction. |
| `--chunk-bytes N` | `import` | `16777216` | Byte cap per committed chunk. Values from 1 through 67,108,864 are accepted. One row over the effective per-row limit fails with a named `422` error. |
| `--resume` | `import` | off | Continues a failed document bulk import: the standing definitions are kept and Phase B skips the ids that already committed (one `id = ANY` query per chunk, not per row). Implies merge semantics for the existing-domain check. |
| `--drop-on-failure` | `import` | off | Drops the target domain when a document bulk import fails in Phase B. **This is not a rollback**: the dropped domain's rows stay in the append-only `mutations` log (see `Domain::Drop`). The CLI prints the residue note after the drop. |

### Batch semantics

Multi-domain exports and imports run sequentially. The chain stops on the first failure — partial state for an export is acceptable (the operator deletes the half-written directory and re-runs; a streaming export discards its own partial tree, and a failed zip/tarball write leaves no archive on disk), but a partial multi-domain import leaves the earlier domains imported and the operator must `db_reset` to retry. Each summary line is prefixed with `[domain]` so the operator can see which domain broke the chain in one stream.

Events are flushed once at the end of a multi-domain import (after every domain succeeded). The import CLI installs an `Event::InProcessManager` — a one-shot run has no subscribers, so the enqueued events are dropped and no Redis connection is needed. The post-commit display_name backfill runs per-domain inside its own `Import.call`.

The `domain:export` summary line lists the doctype, document-view, and collection-view counts, plus the role-template count when the bundle captured any. The import summary lists the created / updated / unchanged counts (split by branch), and adds the role-template counters and the re-merged-roles count when the bundle carried templates.

---

## HTTP + jobs

The same bundle moves over the wire through background jobs. Source files: [`src/domain/portable/routes.cr`](../../src/domain/portable/routes.cr), [`src/domain/portable/export_job.cr`](../../src/domain/portable/export_job.cr), [`src/domain/portable/import_job.cr`](../../src/domain/portable/import_job.cr). The routes register before the document import/export routes, so the `/Api/core/Domain/import` and `/Api/core/Domain/import_export/:job_id` URLs belong to the domain concern, never to the document concern's flat routes for the `core.Domain` doctype.

| Method | Route | Description |
| --- | --- | --- |
| `POST` | `/Api/core/Domain/:id/export` | Query: `wait=true`. Enqueues a `domain_export` job. |
| `POST` | `/Api/core/Domain/import` | Body: the bundle (zip or tarball). Query: `into=<name>`, `merge=true`, `wait=true`. Enqueues a `domain_import` job. |
| `GET` | `/Api/core/Domain/import_export/:job_id` | Job status: `{"id", "status", "error", "result", "details"}`. |
| `GET` | `/Api/core/Domain/import_export/:job_id/download` | Streams the export zip (succeeded exports only — an import has no result file). |

All routes authenticate through the normal JWT middleware. The POSTs require the `X-Requested-With` header (the CSRF rule, with the IAM API-key-bearer bypass). The status and download routes are **requester-scoped**: the job payload carries the requesting account, role, app, and API key, and the route answers only when the full provenance matches the caller. The download also rebuilds the stored caller through `ImportExport::CallerContext` (live account, role, app, grant, and key revalidation), rechecks current read permission on `core.Domain`, and compares the live authorization fingerprint (`HTTP::Caching.export_artifact_fingerprint` for `core.Domain`) with the one recorded in the export job result before it streams the zip. The `wait=true` export success stream runs the same live-principal, read, and fingerprint check immediately before it streams. An unknown job, a provenance or permission mismatch, a missing or mismatched authorization fingerprint, and a pruned download artifact all answer `404`, never `403`, so job ids do not leak.

### Access control

The concern gates on the `core.Domain` document — the same gates the draft / publish / drop lifecycle routes hold:

- **Export** requires **read** on `core.Domain`. A missing domain and a denied read both answer a non-disclosing `404`. A draft domain answers `422` (scratch data is not portable).
- **Import** requires **write** on `core.Domain`: `create` for a fresh import, `update` for a merge onto an existing domain. The gate runs before the `409` conflict check, so a caller without the permission never learns whether the target exists. An invalid `into` name answers `422` with the same grammar `Domain::Publish` enforces (lowercase alphanumeric + dashes, no `_` prefix).

The import also preflights every surface the bundle writes through `Domain::Portable::Import.authorization_error`, with the same caller context, before any write or job row exists: each target doctype needs **create** (new) or **update** (existing on merge); each bundled document view needs **create**, **update**, or **delete** to converge to the bundle; each general collection view needs **create** or **update**; each bundled document row missing on the target needs **create** on its target doctype (the CLI document path); and each bundled role template needs **create** or **update** on `iam.RoleTemplate` plus `RBAC::RoleAuthority.authorize_transition` under the caller's authority ceiling; a bundled `iam.Roles.anonymous` row needs a caller at level 100 (`RoleAuthority.anonymous_write_denial`). A denied preflight answers `403` with the missing key (`Forbidden — missing update on core.DocType`).

A fresh import to a domain name that does not exist creates a **live** domain (never a draft) in one step. The gate is the same `create core.Domain` check the draft door applies. Unlike the draft flow, the importer does not become a domain editor of the imported domain.

Both jobs rebuild the caller's authorization context at execution time (`ImportExport::CallerContext`) and re-run the same gates — including the import surface preflight — an authorization change between enqueue and execution applies. The rebuild revalidates the live account, role assignment, role, app grant, and API key through `IAM::LivePrincipal`; a revoked credential fails the job.

### Definition-only over HTTP

Export over HTTP captures the definition only — there is no `with_documents` equivalent. Read access to the `core.Domain` document must not widen into read access to every document row in the domain, so a bundle that carries a `documents/` section refuses at the import route **and** inside the import job (`422`). The CLI keeps `--with-documents` for operators.

### Enqueue-time validation (import)

The bundle parses synchronously before any job row exists: a body over `artifact.max_upload_bytes` answers `413` (the same cap the artifact upload routes use), a body that is not a zip or gzip answers `422`, an unreadable archive answers `422` with the `Archive::Error` message, a documents-carrying bundle answers `422`. The parsed bundle supplies `source_domain`, so the target (`into` \|\| `source_domain`) resolves and the gates run before enqueue. On success the bytes store as an ownerless artifact (`ImportExport::Artifacts.put`), the payload carries the artifact id only, and the response is `202` `{"job_id", "target_domain", "status_url"}` (export: `{"job_id", "status_url"}`). With `wait=true` the request polls until the row is terminal or `import_export.wait_timeout_s` passes; the timeout falls back to the `202` enqueue body. An expected failure answers `422` with the error; a crash-class failure answers `500`.

### `domain_export` job

`Portable::ExportJob < Jobs::Handler`, kind `domain_export`, `max_attempts: 1`, the queue's long lease horizon (`jobs.long_lease_ttl_s`). The payload carries `{domain, account_id, role_id?, app_id?, api_key_id?}` — `role_id` is the qualified `iam.Roles` reference (`CallerContext.role_reference`, the form the execution-time rebuild resolves). Each run: the read gate re-runs, `Portable::Export.call` builds the in-memory bundle (definition-only), `Archive.write` produces `{domain}.facet-domain.zip`, the bytes store as an ownerless artifact, the temp file is deleted, and the job result records `{artifact_id, doctype_count, document_view_count, collection_view_count, role_template_count, format: "zip", authorization_fingerprint}`. The fingerprint binds the artifact to the caller's authorization state on `core.Domain` (`HTTP::Caching.export_artifact_fingerprint`: role policy, visible tags, app grant, resolved scope inputs, definition state, collection version). Retrieval surface: the download URL in the notification — the job download route and the wait-mode success stream enforce full caller provenance, rebuild the live principal, recheck read permission, and compare the live fingerprint with the stored one; a missing or mismatched fingerprint answers `404`. The generic artifact gateway never serves it (no `_account` owner row exists, so no grant can bind; the durable `job_artifacts` marker also refuses a legacy `_account` row from an older version through `Artifact::Store.job_artifact?` at both the account-access check and the operator fallback, even after the job row is pruned). Retention does not change — the artifact still prunes with the dangling-sweep window.

### `domain_import` job

`Portable::ImportJob < Jobs::Handler`, kind `domain_import`, `max_attempts: 1`, the same lease horizon. The payload carries `{bundle_artifact_id, source_domain, into, merge, account_id, role_id?, app_id?, api_key_id?}`. Each run: the stored bytes spool to a temp file, `Archive.read` parses the container (zip or tarball, by magic bytes), the documents-section guard, the write gate, and the `Import.authorization_error` surface preflight re-run, and `Portable::Import.call` applies the whole bundle in its one outer transaction. The success result is the import counters (`{domain, created, doctypes_created, …, documents_created, role_templates_created, role_templates_updated, role_templates_unchanged, roles_remerged}` — always `0` documents). Expected failures (unreadable bundle, documents section, denied gate, authoring-gate rejection, version-gate rejection, `409` conflict) return a `Failed` result. When the refusal carries structured `ValidationError`s (a schema, authoring, or version gate), the status route surfaces them in a top-level `details` array — one entry per broken field (`{field?, message, code?}`) — beside `error`; the same list rides the `domain_import_failed` event and the notification. The internal `expected` marker stays inside the job row: the status route drops it, so the caller-facing `result` is null on a failure. The wait mode maps an expected failure to `422`; a crash-class failure (vanished artifact, database error) answers `500`.

### Import cleanup

`Archive::Bundle#close` is idempotent. The HTTP import stage and the import job close each parsed bundle in `ensure`. The job also deletes its spool tempfile in `ensure`. A failed artifact copy deletes the partial spool before it raises. Direct document export returns a `SpoolDocumentSource`; its caller closes the bundle after the last read to remove the temporary tree. Publish closes its spool in `ensure`. Failed direct exports discard the writer and remove the spool. The existing route upload cleanup and CLI bundle cleanup remain in place.

### Completion events and notification

Every terminal outcome publishes one event on the `core.Domain` stream — `domain_export_completed` / `domain_export_failed` / `domain_import_completed` / `domain_import_failed` — with the job id as the document id, the requesting account as `actioner_id`, no `mutation_id`, and an explicit empty fanout channel list (the same shape as the document import/export events; webhooks opt in by naming the event). The notification to the requesting account points at the `core.Domain` document itself (id = the domain name), not at a doctype document.

---

## Service API

All modules are top-level singletons whose entry points return `Result | Facet::ServiceError`.

### `Domain::Portable::Export`

| Method | Returns | Notes |
|---|---|---|
| `Export.call(db, source_domain, *, with_documents = false, omit_secrets = false, batch_size = nil, batch_bytes = nil, max_row_bytes = nil)` | `Export::Result \| Facet::ServiceError` | Builds an `Archive::Bundle` with eager definitions. Refuses a `draft = true` domain with a `422`. Returns `404` when the source domain does not exist. Every `iam.RoleTemplate` whose permission lines govern the source domain is captured into `bundle.role_templates` (see *Role templates* below). With `with_documents: true`, the call runs the snapshot stream into a temporary spool and returns a lazy `SpoolDocumentSource`; it does not retain the document set. The caller closes the bundle after its last read, which removes the spool. The `core` domain is never captured as documents. `omit_secrets: true` replaces every `secret` marker with `null` (`SecretStripper`) — the secret state is lost and the fields import unset. |
| `Export.stream(db, source_domain, *, omit_secrets = false, writer, batch_size = nil, batch_bytes = nil, max_row_bytes = nil)` | `Export::Result \| Facet::ServiceError` | The streaming `--with-documents` export — the CLI's path. The capture runs in **one `REPEATABLE READ, READ ONLY` transaction**, so every doctype read sees the same point in time. Each doctype streams through one incremental SQL cursor in id order, with batches capped at 1,000 rows and 8,388,608 bytes by default. One row over 8,388,608 bytes fails with a named `422` error. A row that crosses a cap starts the next batch without a requery, so each source row is decoded once and order has no gaps or duplicates. `omit_secrets` strips per row. The definitions section writes first; a refusal before the first row leaves the writer untouched. The caller owns the writer lifecycle: `close` on success, `discard` on any failure. |

`Export::Result` carries the `bundle` plus the five summary counts (`doctype_count`, `document_view_count`, `collection_view_count`, `document_count`, `role_template_count`) so the CLI can print without re-querying.

`Portable::BatchBudget` holds the portable batch defaults as class properties. At CLI and server boot, `portable_export.batch_rows`, `batch_bytes`, and `max_row_bytes` set `export_batch_rows`, `export_batch_bytes`, and `export_max_row_bytes`. `portable_bulk.chunk_rows`, `chunk_bytes`, `max_row_bytes`, `cli_max_chunk_rows`, and `cli_max_chunk_bytes` set the matching `bulk_*` and `cli_*` properties. `export_limits` and `bulk_limits` accept optional row, byte, and per-row overrides. `Limits#accumulator` returns the row-plus-byte counter used by export, publish, and bulk import. The counter flushes before the next row crosses either batch cap and raises `RowTooLarge` when one row cannot fit in an empty batch.

### `Domain::Portable::Import`

| Method | Returns | Notes |
|---|---|---|
| `Import.call(db, bundle, *, merge = false, into = nil, identity = nil, override_drift = false, package_mode = false, bulk_documents = false, resume = false, chunk_size = nil, chunk_bytes = nil, max_row_bytes = nil, merge_document_cap = nil)` | `Import::Result \| Facet::ServiceError` | Applies the bundle to the database. `bulk_documents: true` (the CLI's `--with-documents` import) routes a document bundle through the two-phase bulk path (`BulkDocuments`) on a fresh target, or resumes one with `resume: true`; a merge with documents stays on the single-transaction per-row path, capped at `merge_document_cap` or `import_export.max_import_rows` (default 100,000) with a `422` that points at a fresh import. The single-transaction import runs the write door's structural validation on every bundled document row (F09-01 — defaults, normalization, required/unknown/type checks), the same authoring validation the document pipeline runs on `iam.Roles`, `core.DomainGrant`, `app.App`, and `core.Domain` rows (B-277), the same battery on every bundled doctype definition (B-302 — see Authoring gate on bundled definitions), and the hard replication invariants — a row that fails one of them rejects the whole import with a `422` that names the doctype and the row. `identity` pins an explicit package lineage on the bundle's role templates (`Import::PackageIdentity`, `package` + `version`) — `nil` derives it from the bundle. `override_drift: true` overrides the role-template drift refusal (`422 template_modified`) — the dev watcher's sync passes it because the folder is the authority; the CLI and HTTP paths keep it strict. |
| `Import.authorization_error(db, bundle, target_domain, merge_onto_existing, caller)` | `Facet::ServiceError? \| Nil` | Preflights the caller's write permissions for every surface the import writes before any mutation: target doctypes (`core.DocType` create/update), document views (`core.DocumentView` create/update/delete), collection views (`core.CollectionView` create/update), new bundled document rows (create on the target doctype), and bundled role templates (`iam.RoleTemplate` create/update plus `RBAC::RoleAuthority.authorize_transition`). Returns the first `403` refusal, or `nil` when the caller may run the import. |
| `Import.documents_authorization_error(db, documents, rewrite_map, caller)` | `Facet::ServiceError? \| Nil` | Preflights `create` on the target domain and doctype for each bundled document row that is not yet live, and requires a level-100 caller for any bundled `iam.Roles.anonymous` row (`RoleAuthority.anonymous_write_denial`). Shared by the import and the package upgrade seed preflight. |

`Import::Result` carries the resolved `domain` name, a `created` flag (true on fresh import, false on merge), per-type created / updated / unchanged / deleted counters (plus `documents_created` when the bundle carried documents), the role-template counters (`role_templates_created`, `role_templates_updated`, `role_templates_unchanged`, `roles_remerged`), and `grant_tickets`.

### `Domain::Portable::BulkDocuments`

The two-phase bulk import of a bundle's documents — the CLI's `--with-documents` path on a fresh target. See *Bulk document import* below for the phases.

| Method | Returns | Notes |
|---|---|---|
| `BulkDocuments.call(db, bundle, target_domain, *, resume = false, existing = false, chunk_size = nil, chunk_bytes = nil, max_row_bytes = nil)` | `Import::Result \| BulkDocuments::Failure` | Runs Phase A (definitions + validation, one transaction) and Phase B (chunked writes). The defaults are 5,000 rows and 16,777,216 bytes per chunk, with an 8,388,608-byte hard row limit. Raises nothing on a row refusal — the failure is the returned value, the same output contract `Import.call` holds. `existing: true` (a resume) skips the definition pass and validates against the standing definitions. `Failure` is a `ServiceError` subclass that additionally carries `last_committed` (`qualified`, `doc_id`, `source_label`) — the point a `--resume` continues from. |

### `Domain::Portable::Archive::DocumentSource`

The reader-side abstraction over a bundle's `documents/` section. The bundle holds the definitions eager and the documents behind a source, so a document bundle never loads its rows into memory. One file per form under `src/domain/portable/archive/document_source.cr`:

| Implementation | Reads | Notes |
|---|---|---|
| `DocumentSource::Directory` | a bundle directory tree | `*.jsonl` shards stream line by line; `*.yml`/`*.json` per-file entries read one at a time. A doctype directory holding both kinds is refused eagerly, at open. A tarball extracts to scratch and reads through this class; `close` removes the scratch. |
| `DocumentSource::Zip` | a `.zip` bundle in place | Per-entry random access through the zip central directory — no scratch extraction. The layout check is lazy: it runs on the first access to the `documents` group. |
| `DocumentSource::Memory` | an in-memory hash | The form `Package::Install` and `Package::Upgrade` hold for bounded seed rows. |
| `Portable::SpoolDocumentSource` | a temporary shard tree | Direct document export and publish fill the tree in bounded batches. Each path keeps one incremental SQL cursor open per doctype across batch writes. A row that crosses a row or byte cap starts the next batch without a requery, so each source row is decoded once. Readers stream the tree through the normal shard decoder. `close` removes the tree. Array access caches only the explicitly requested doctype as an editable overlay. |
| `DocumentSource::Empty` | nothing | The definition-only bundle. |

The shared API is `each_doctype` → `each_document(qualified) { \|DocumentEntry\| }`, plus `present?`, `size` (streaming count), and the explicit materialization helper `to_hash`. `DocumentSource.read_shard` decodes a JSONL shard and raises `Archive::Error` naming the shard and the 1-based line number on a malformed line. It reads at most `Archive.max_document_entry_bytes` for each line before it builds the JSON tree. Per-file YAML and JSON document entries use the same cap. `DocumentSource::ShardWriter` is the write side: it appends `documents/{qualified}/{NNNNN}.jsonl` shards of at most `SHARD_LINES = 10,000` lines.

### `Domain::Portable::Archive`

In-memory model + readers/writers. One file per concept under `src/domain/portable/archive/`: `bundle` (the model, the format constants, and the entry records), `writer` (directory, tarball, and zip writers, with the YAML emitter), `reader` (directory, tarball, and zip readers, with the archive IO and slug helpers), `zip_preflight` (bounded ZIP end-record checks), and `yaml_encode` (the YAML → JSON call point). `archive.cr` is the require root.

Auto-detects directory, zip, and tarball forms — by `File.directory?`, the path extension, and the file's magic bytes.

| Method | Returns | Notes |
|---|---|---|
| `Archive.read(path)` | `Archive::Bundle` | Raises `Archive::Error` on a missing bundle, unknown `format_version`, an unreadable archive, a limit refusal, or an unsafe tar or zip entry name. |
| `Archive.write(bundle, path)` | `String` (absolute path written) | A path ending in `.zip` produces a zip archive (`Compress::Zip::Writer`); `.tar.gz` / `.tgz` produces a tarball via the system `tar` binary; any other path is treated as a directory and created if absent. Refuses to clobber a non-empty directory that does not look like a bundle (no `bundle.yml`). |
| `Archive.tarball?(path)` | `Bool` | True for paths ending in `.tar.gz` or `.tgz`. |
| `Archive.zip?(path)` | `Bool` | True for paths ending in `.zip`, or any file whose first four bytes carry one of the `PK` magic signatures. |
| `Archive.collection_view_slug(id, name)` | `String` | Sanitised slug for a `core.CollectionView` on disk. Opaque to import. |
| `Archive::FORMAT_VERSION` | `Int32` | Bundle format version the writer emits. Currently `2`. The reader also accepts `1` (see *Format history* above). |

### Reader resource limits

`Archive.read` enforces four concern-level class properties. The `portable_archive:` YAML section sets them at CLI and server boot. The YAML keys have the same names as the properties below. A caller or a spec can assign a new value before the read. An entry exactly at a limit stays valid.

| Property | Default | Scope |
| --- | --- | --- |
| `Archive.max_expanded_bytes` | 1,073,741,824 bytes (1 GiB) | Total expanded file bytes in one tar or zip read. |
| `Archive.max_entries` | 100,000 | Total tar headers or zip central-directory entries. Tar extension headers also count. |
| `Archive.max_metadata_bytes` | 16,777,216 bytes (16 MiB) | Each `bundle.yml` and definition entry read. |
| `Archive.max_document_entry_bytes` | 8,388,608 bytes (8 MiB) | Each JSONL line and each per-file document entry. |

Limit errors use `Archive::Error`. They name the archive entry path. Metadata and document byte-limit errors also carry a line number. The document source captures its document-entry limit when the bundle opens.

Entry parsing goes through `Util::YamlInclude` (the `!read_file` tag driver), then converts the parsed YAML value to `JSON::Any` with `Util::YamlJson.to_json_any` (`src/util/yaml_json.cr`). The converter is generic; the archive keeps a private call point for it in `archive/yaml_encode.cr`.

### Container handling

**Zip** — produced and consumed by the stdlib `Compress::Zip` (no external binary, no new shard). The writer builds the directory tree in a tempdir, adds every file as a flat entry under its relative path, then removes the tempdir. Before the stdlib loads the central directory, the reader checks its entry count through a bounded end-record read. It then streams every file entry through one expanded-byte budget, including `documents/` entries. Definition files go to scratch. Document bytes are counted without a scratch file, and their measured sizes bound later random-access reads. Entry names validate before extraction: a name that is empty, absolute, contains NUL, or carries a `..` segment aborts the whole read. The reader locates the `bundle.yml` (one or two levels deep — a single top-level wrapper directory is supported), then delegates to the directory reader. CRC32 checksums verify on read.

ZIP preflight reads at most the last `65 * 1024` bytes (65,536 bytes) of the file. It selects the last end-of-central-directory (EOCD) signature in that window. The selected record must contain all 22 bytes. Its declared comment must end exactly at the file end. An invalid or ambiguous layout raises `Archive::Error`. The reader does not try an earlier signature after a later signature fails.

Preflight rejects an over-cap legacy entry count before ZIP64 resolution. Crystal allocates its entry array from the legacy 16-bit count. Therefore, a legacy `UInt16::MAX` count requires a cap of at least 65,535. This rule applies even when the ZIP64 count is smaller. The resolved ZIP64 count is checked against the cap after resolution.

**The zip caps.** The stdlib zip writer has no zip64: the central directory counts entries in a `UInt16` and carries `UInt32` offsets, so the format breaks at 65,536 entries (the stdlib raises past the cap only after writing the local headers, which leaves a corrupt file) and at 4 GiB. The writer therefore refuses **before** it writes any byte of the archive: `Archive.zip_max_entries` (default 65,535) and `Archive.zip_max_bytes` (default 4 GiB) are checked against the finished tree at finalize, and an overrun raises an `Archive::Error` that names tar.gz as the way out (`facet domain:export --output <path>.tar.gz`). No file stays on disk. A writer exception at any point also removes the partial `.zip`. Both caps are class properties, so a spec can inject a small cap. **A document export should write tar.gz or a directory** — the sharded layout keeps the entry count at one shard file per 10,000 documents, but the 4 GiB cap still bounds a zip bundle's total size.

**Tarball** — produced and consumed by shelling out to the system `tar` binary (`Process.run("tar", ["-czf", …])` for write, `tar -xzf` for read). Facet assumes a Unix-like environment — no shard is added for tarball support. The writer builds the directory tree in a tempdir (`File.tempname` under `Dir.tempdir`), invokes `tar -czf` from that directory so archive entries are relative, then removes the tempdir; a failed run removes the partial tarball. Before extraction, the reader streams the tar headers through the same entry and byte budgets. It handles PAX records and GNU long names. It refuses unsafe names, escaping links, sparse entries, and special files. Safe internal symlinks and hard links remain valid. After the preflight, the system tar extracts into a tempdir. The reader locates the `bundle.yml`, then delegates to the directory reader. `close` removes the scratch, including for a definition-only bundle.

The HTTP surface produces and accepts zip; the import route also accepts tarballs (detected by magic bytes). The CLI writes tarballs and directories for `--with-documents` exports (zip only for definition-only bundles that fit the caps); the fixture bundles are directories.

---

## What the bundle contains

| Source row | Captured? | Notes |
|---|---|---|
| `core.Domain` | yes | The single document for the source domain. The `draft` flag is rewritten to `false` on import — a bundle never resurrects a draft. Any declared hook scripts are externalized to `hooks/{i}-{hook_id}.lua` sidecars. |
| `core.DocType` (every non-deleted doctype whose `content.domain` equals the source domain) | yes | Qualified id (`{domain}.{doctype}`) is the file basename. The lifecycle `script` is externalized to a co-located `doctypes/{Qualified}.lua` sidecar. |
| `core.DocumentView` (every non-deleted child of each doctype, joined via `meta.parent_id`) | yes | Keyed by qualified doctype, enumerated by `kind`. Children are always definition-owned — there is no personal DocumentView. |
| `core.CollectionView` — **general** (owner-less) | yes | Personal views (`owner_id` present) are excluded — they are user data. See [`doc/backend/collection-view.md`](collection-view.md) → General vs Personal. |
| `core.CollectionView` — personal | no | User data; never exported, never deleted by merge. |
| `iam.RoleTemplate` (every template whose `permissions[].on` lines govern the source domain) | yes | Captured under `role_templates/{name}.yml` — see *Role templates* below for the selection rule and the import gate. When the source domain is `iam` itself, template rows are excluded from `documents/` — the dedicated section carries them. |
| Document data (any user doctype's live documents) | **opt-in** (`--with-documents`) | Default off. When enabled, every non-deleted document of every user doctype in the source domain is carried under `documents/{qualified}/{NNNNN}.jsonl` — JSONL shards of at most 10,000 documents each (see *Document shards*). The `core` domain is never captured as documents — those rows are already carried as definition entries. |

---

## Role templates

A bundle carries every `iam.RoleTemplate` whose permission lines govern the source domain. Templates are instance-global rights definitions, so they travel with the domain they govern and land in the target's `iam` domain on import — independent of `--into`. Composed roles and accounts stay instance-local; the receiving admin composes roles from the imported templates (see [`rbac.md`](rbac.md) → Role templates and composition).

### Export selection

A template qualifies when at least one `permissions[].on` path names the source domain — a leading-segment match with the same path grammar `Domain::Check.check_template_paths` walks (`crm.Deal`, `crm.Deal.Child`, `crm.*`). A template whose only lines are `*.*` does **not** qualify: an `*.*` line is instance-level (an admin template), not a right that governs one domain. Rows export ordered by id for a stable bundle, `meta.parent_id` is dropped (aggregate roots have none), and the stored `content` is carried verbatim — including any existing `source` stamp; the importing side decides what to do with it.

### The package-lineage gate

The import applies the `role_templates/` section in **both** branches (fresh and `--merge`) — templates are instance-global, so the branch split that governs doctypes does not apply. The pass runs after the doctypes land (the authoring gate resolves scope aliases against registered doctypes — the same ordering constraint the iam fixture bundle follows: `production` before `iam`) and before the documents pass.

For each `role_templates/{name}.yml`:

| Target `iam.RoleTemplate.<name>` | Behaviour |
|---|---|
| Absent | **Create.** Stamp `source` (below). |
| Present, `source.package` = bundle package, content identical | **No-op.** No mutation, no event. |
| Present, same package, content differs, stored hash version stale | **Refuse `422 template_modified`.** The template was hand-edited in the app since the last import; a merge would silently overwrite the edit. The operator discards the edit, or detaches and deletes the template by hand. |
| Present, same package, content differs (no drift) | **Merge.** Update the content, refresh `source.version`, then propagate (below). |
| Present, no `source` | **Refuse `422`.** The name is held by a hand-authored template; the admin detaches, renames, or deletes it first. |
| Present, `source.package` different | **Refuse `422`.** Forked or colliding lineage; a human decides. |

The comparison is content, not the stored version string: the import strips `source` from both sides, normalizes the bundled content through the live `iam.RoleTemplate` definition (defaults + `Document::Normalize`), and compares canonical JSON. A re-import of the same bundle is therefore a content no-op. A template that leaves the bundle stays on the target — the import never deletes; deletion stays manual, and `409 template_in_use` keeps protecting referenced rows.

Refusals use the established error convention and name the bundle file: `Bundle document 'iam.RoleTemplate.sales_rep' from role_templates/sales_rep.yml: …`. The whole import rolls back — no partial template set.

### Version hash and drift self-check

The default `source.version` is the first 12 hex chars of the SHA-256 of the canonical JSON of the content minus `source`. Same content gives the same version, so a re-export needs no hand-bumping, and the stored hash doubles as the hand-edit detector: the drift self-check reads the stored version only when it is hash-shaped (`[0-9a-f]{12}`). A non-hash version (for example a caller-supplied semver stamp through the explicit identity below) skips the self-check — that path owns its drift through its own fingerprints.

### Stamp semantics

- The identity comes from the bundle by default: `source = {package: bundle.source_domain, version: <content hash>}`. The package is the **bundle's** `source_domain`, read before `--into` renaming — the lineage is the bundle, not the landing name.
- `Import.call` accepts an explicit identity (`identity: PackageIdentity`, `package` + `version`); the caller's values then land verbatim. Every other rule of the gate — lineage refusal, no-op, propagation, never-delete — stays the same.
- Create stamps `source`. A merge refreshes `source.version` and keeps `source.package` — the original lineage never changes.
- A `source` carried inside the bundle is **always ignored** — stripped before the hash and the compare, never written. Lineage is decided by the bundle that lands the row, never by a value riding in it.

### Rewrite under `--into`

When the import renames the domain, every `permissions[].on` path, every `permissions[].except[]` path, and every `visible_tags` map key whose leading segment names the source domain is rewritten to the target — the shared `rewrite_leading_segment` primitive. `except[]` carries doctype paths exactly like `on` does. Without the rewrite the imported templates would govern a domain name that no longer exists, and every line would go dangling (`Domain::Check` warns `dangling_template_path`).

### Row gates and propagation

A template row goes through the same battery a bundled document row goes through: the authoring gate (`validate_document_authoring!` runs `RBAC::Validator.validate_permissions_for` for the `iam.RoleTemplate` branch exactly as for `iam.Roles`), the schema pass, the unique-constraint check (`name` is unique), and the projection-GUC staging. `visible_tags` values get only the advisory warn-level tag check (`validate_tags`) — not part of the hard gate.

On a merge, after the template mutation lands, the import calls `Document::RoleTemplatePropagation.call` inside the import transaction: every live role whose `template_refs` contains the template re-merges in the same transaction, each role write carrying `cause_parent` → the template mutation → the import (root cause `role_template_import`), so the audit chain reads "this role changed because the bundle landed". The propagation runs under `RBAC::AuthContext.system` — the bypass tier the CLI already operates under; an import-driven re-merge must not fail because the operator's own level sits below the template ceiling.

### Counters

`Import::Result` carries `role_templates_created`, `role_templates_updated`, `role_templates_unchanged`, and `roles_remerged`. The CLI import summary prints them, the HTTP import job result carries them, and the watcher summary picks them up.

### The dev watcher

The watcher calls the same `Import.call` with `override_drift: true` — in the dev loop the folder is the authority, so a template hand-edited in the app is overwritten by the folder content and re-merged on the next sync. The refusal stays strict on the CLI and HTTP paths. See [`dev-domain-watcher.md`](dev-domain-watcher.md) → Role templates.

---

## Import behaviour

### Atomicity

The single-transaction path: `Import.call` wraps every mutation in **one outer transaction** (`Database.with_transaction(db, ignore_if_set: true)`). Any `ImportError` raised inside aborts the transaction; no partial state remains. The caller receives a `ServiceError` (422 or 409) with the rejection reason. This is the merge path, and the path `Domain::Publish`, `Package::Install`, and `Package::Upgrade` share — those callers need all-or-nothing and their bundles are bounded.

The fresh `--with-documents` CLI import does **not** use one transaction — a million-row import would pin the WAL and locks for hours. It uses the two-phase bulk path (see *Bulk document import* below): Phase A (definitions + validation) is all-or-nothing, Phase B commits in chunks, and a Phase B failure leaves the rows committed so far standing. A fresh bulk import is therefore not all-or-nothing across the documents; only Phase A is. `--drop-on-failure` tears the domain down instead of resuming, but the dropped domain's mutation rows stay in the append-only log — that residue is accepted and documented, not hidden.

### Schema validation on bundled documents

A bundled document lands through `Mutation::Client.create`, so the import runs the write door's structural pass itself (F09-01): `Document::ApplyDefaults`, `Document::Normalize`, then `Document::Validation` — required fields, unknown and server-owned keys, and every field type check (enum membership included). The import runs the pass as a system write (`allow_system_writes: true`), so a snapshot may carry the server-owned values the stored content holds: read-only, replicated, and computed (`data`) fields land verbatim (the Lua compute pass re-runs on the next normal mutation). A caller write through the REST door keeps every refusal. The reference-existence check is skipped: a domain may be imported in several parts, so a row may name a target that lands in a later bundle (see Cross-domain references). A row that fails the structural pass aborts the import with a `422` naming the row and the bundle file; nothing lands.

### Unique constraints on bundled documents

**Single-transaction path.** Every document row the import creates is also checked with `Document::UniqueConstraint` against the target's live rows (and earlier rows of the same batch) inside the import transaction. A violation aborts the import with a `422` naming the bundle file (`documents/<qualified>/<doc_id>.yml`) and the field; no colliding row lands. A non-colliding merge still succeeds.

**Bulk path.** Phase A detects a duplicate value *inside the bundle* before any write. A temporary table keyed by target doctype, unique path, SHA-256 value hash, and exact scalar text refuses the second occurrence with the field, the row, and the shard line. The exact text prevents a hash collision from refusing different values. Null and non-scalar values keep their existing skip behavior. `ON COMMIT DROP` and the Phase A cleanup remove the table on commit or rollback, and the definitions roll back with a refusal. Phase B drops the per-row existence probe (a fresh domain holds nothing) and the per-row unique probe — the partial unique index (`unique_btree` on `content->>'field' WHERE domain = … AND doc_type = … AND deleted_at IS NULL`) is the real enforcer. A `23505` from a chunk maps back to the bundle file, line, and field: the probe replays the failed chunk one row at a time inside one transaction that always rolls back — a savepoint per row, the first failing row names the failure, and nothing the probe writes commits (a transient database failure that re-runs clean surfaces unchanged).

### Authoring gate on bundled definitions

Before the import persists a bundled definition it runs the authoring battery the REST door runs on a `Doctype::Create` save (B-302): `Doctype::Validation.validate`, `ScriptValidator.validate`, `DraftTargetCheck.validate`, and `RBAC::Validator.validate_named_scopes_for`. The gate covers both persist paths — the fresh branch and the merge branch's missing-doctype create. On the merge branch's version-gated update the schema and script checks already ran inside `validate_version_gate!`; the draft-target and named-scope checks run there too. A bundled definition the authoring API would refuse therefore never lands: the first violation aborts the import with a `422` naming the qualified doctype id, and the transaction rolls back. Imported domains are never drafts (a draft bundle is rejected before any write), so the strict validators run unconditionally.

An empty `script` is "no script": the direct `ScriptValidator` pass only runs when the script is non-empty, mirroring `Doctype::Validation`'s empty-script branch. A definition that declares `actions` or `migrations` with an empty script is still refused — `Doctype::Validation.validate` rejects it with "actions are declared but no script is defined".

### Bundle identity gate on bundled definitions

A bundled definition must agree with its container file. The `doctypes/{Qualified}.yml` file name is the doctype's identity — the import keys the landed row, its views, and its documents on it — while the definition's own `domain` and `doctype` fields ride in the content. The import refuses (`422`) a definition whose qualified name does not match the file name: a file renamed without a content update would land a row whose id and content disagree. The REST door derives the id from the content, so no re-save can repair the state, and every content-keyed reader (doctype catalogue, doctype registry) stops matching the id-keyed rows — an app's grants tab then shows nothing granted while the consent summary still names the target. The import stamps the declared `domain` to the target domain before the check, so only the `doctype` field can drift here; a package build catches domain drift too, at `Package::Archive.validate` (see [`packages.md`](packages.md)).

### Seed-owned doctype definitions

The embedded seed corpus (`Doctype::Seed`, `data/seeds/`) owns every seeded/system doctype definition. The import refuses (`422`) a bundled definition for a seeded doctype that differs from the canonical seed definition: the seed corpus is the source of truth, and the next boot reconcile would revert the change. A bundled definition with content identical to the seed passes (the `iam` fixture bundle re-declares `iam.Account`, `iam.LoginEvent`, and `iam.Roles` unchanged), so a bundle can restore the seed content over drifted live data. The gate runs on both the fresh and merge paths and compares the bundled definition against the canonical seed with shape noise normalized.

### Secret-leaf gate on bundled documents

A bundled document row bypasses the document pipeline, so the secret gate the write door runs never saw it — the schema gate's `Document::Validation` pass runs `SecretType#validate` first, and the import also runs the full secret gate on every bundled row (B-370): `SecretType#validate` for the leaf shape (a plaintext string or a malformed marker answers `422` naming the field), then `Secrets::Adoption.call` for handle/marker semantics. A bundle carries no secret material: a stage handle has no staging row on the importing instance, and a shape-valid marker with no matching slot row is a forged state — both refuse with `422`, and the transaction rolls back, so no mutation row persists. The payload is never redacted or rewritten (`mutations` is the replay source). A bundle whose `secret` leaves are absent or `null` imports unchanged. To move a domain that carries set secrets, export it with `--omit-secrets`: every marker becomes `null`, so the bundle imports and the fields land unset (the secret state is lost).

### Replication invariant gate

After every bundled definition lands (fresh and `--merge`), the import runs `Replication::Validator.validate_invariants` over each one — the same hard gate `Doctype::Create` and `Doctype::Update` run before persist. The first violation aborts the import with a `422` naming the doctype, and the transaction rolls back, so no partial bundle remains. The check runs after the whole doctype loop, not per doctype: a bundle may order the consumer before its producer, and a per-doctype check would silently skip a source that has not landed yet. The bundled `$force` flag does not relax the gate.

### Grant tickets for cross-domain edges

After the bundled doctypes land (fresh and `--merge` both), the import runs the same `Grants::PublishTickets` scan the publish flow runs over the landed definitions and the target domain's hooks: every outbound cross-domain edge files or merges a `core.DomainGrant` ticket in the producer's subtree (see [`domain-grants.md`](domain-grants.md) → Import flow). The import is a system actor, so tickets file **inactive** — the producer's acceptance stays explicit. `Import::Result.grant_tickets` carries the report; the CLI prints one line per ticket. An imported replicate edge is therefore never silently inert: the ticket exists, waiting for the producer's activation.

### Reader errors name the file

Every unreadable entry aborts the read with an `Archive::Error` naming the path — a YAML syntax error (`<file>: line N: …`), a missing entry file (`<file>: file does not exist`), or a missing `!read_file` sidecar. The CLI renders one clean line; no Crystal backtrace reaches the operator.

### Branches

| Target domain state | `--merge` | Behaviour |
|---|---|---|
| Does not exist | off (default) | Fresh import — creates the domain, every doctype, every view. No version gate (the bundle is the initial state), but the authoring gate on bundled definitions still runs. The bundle's composition graph must close: every `children:` entry reciprocated by a `member_of` on its target and vice versa (`Doctype::Composition.validate`, hard `422` on a one-sided edge). |
| Exists | off | Rejected with `409 "Domain … already exists; pass --merge to overwrite."` |
| Exists | on | Merge — every bundled doctype goes through the version gate, DocumentViews are reconciled to match the bundle (created / updated / deleted), general CollectionViews are upserted (created / updated; **never** deleted — see below). |
| Does not exist | on | Fresh import — identical to the default branch: the domain, every doctype and every view are created. No version gate. `--merge` never fails on the target's existence. |

### `--into` rename

`--into targetname` remaps the bundle's `source_domain` to `targetname` before applying. Every qualified doctype id (`{source}.{doctype}` → `{target}.{doctype}`), every doctype `content.domain`, every same-domain reference target declared inside doctype definitions (`fields[*].doctype`, including `items` / `properties` / dictionary `values` sub-schemas — the same relink publish uses, see [`draft-domains.md`](draft-domains.md) → Reference-target relink), every `core.DocumentView` `parent_doctype` and the `doctype` each relation node names in its `template` (the same view-template relink), every child `meta.parent_id`, every document id, every reference token inside document content, and every document `meta.parent_id` is rewritten to the target identity. The bundle's `core.Domain` content has its `id` and `draft` fields rewritten too.

When multiple bundles are imported in one batch, `--into` accepts a comma-separated list aligned with the positionals (`a.facet-domain,b.facet-domain --into x,y`); each value renames its own bundle. A single `--into` value combined with multiple paths is rejected. `--into` is orthogonal to `--merge` — a bundle can be cloned into a fresh target under a new name, or merged onto an existing target under a new name.

### Version gate (merge branch)

Mirrors `Doctype::Update`'s gate. Each bundled doctype is upserted against the target's live projection. Rejections surface as `422` with the specific reason (messages are prefixed with the bundled doctype's qualified id).

The gate compares the shape of stored documents. Presentation, authoring, access, and derived-template metadata can change at the same version. *Additive* below applies only within that shape; not every same-version edit must be additive.

| Condition | Rejection |
|---|---|
| Doctype identity (`doctype` field) changed | `"doctype identity cannot change (old → new)"` |
| `domain` field does not match the target | `"domain field 'X' does not match target 'Y'"` |
| `schema_version` decreased | `"schema_version cannot decrease (current: N, got: M)"` |
| `schema_version` jumped more than +1 | `"schema_version must be exactly N+1 (got: M) for a breaking change"` |
| Same version with `migrations` | `"same-version edit must not include migrations (use schema_version + 1)"` — never relaxed by `$force` |
| Same version, field removed without `$force` | `"same-version edit cannot remove fields: … Use schema_version bump with a migration, or pass $force: true."` |
| Same version, field type change without `$force` | `"same-version edit cannot change type of field 'name' (old → new). Use schema_version bump with a migration, or pass $force: true."` |
| Same version, any other non-additive stored-document shape change without `$force` (nested sub-schema edits, `collection` flips, constraints, enum key removal/reorder, reference target or behavior, `children`, `member_of`) | `"<qualified>: same-version edit cannot change the doctype's data shape: <a; b>. Use schema_version bump with a migration, or pass $force: true."` — within that shape, additions (new field key, new enum key, new nested property key, new `children` entry) stay legal. Metadata outside the shape also stays legal; see [`doctype-system.md`](doctype-system.md) → Version gate |
| Version bump whose migration function is missing | `"script validation failed"` — the script-validation detail names the missing function (`"Migration from vN expects function 'f' in script, but it was not found"`) |

The bundled doctype's `$force: true` flag (set on the source definition root) is honoured — it relaxes the same-version stored-document shape rejections (field removal, field type change, and every other non-additive shape change listed in the table above), as an editor-driven `Doctype::Update` with `$force` does. It does **not** relax the same-version `migrations` guard, and the version rules (no decrease, no jump past +1) stay enforced. The flag is stripped before persist, so the stored row and a re-exported bundle never carry it.

### Document-view reconciliation (merge branch)

For each doctype in the bundle, the target's live DocumentViews are compared by `kind`:

- Bundle carries no views for the doctype → the target's views stay untouched. The bundle states nothing about views: a bundle may re-declare a doctype without owning its views (for example, the `iam` fixture bundle re-declares the seed doctypes whose views the core seed owns). Same rule as the collection-view reconciliation below.
- Bundled kind absent from target → created.
- Bundled kind present and content differs → updated via `Mutation::Client.update` (JsonDiff).
- Bundled kind present and content identical → unchanged.
- Target-only kind (not in bundle) → soft-deleted via `Mutation::Client.delete`. This applies only when the bundle carries at least one view for the doctype — a merge import cannot delete every view of a doctype; delete views explicitly instead.

### Collection-view reconciliation (merge branch)

General `core.CollectionView` rows are matched by `content.name`. Bundled views not on the target are created; existing views with differing content are updated. **Target-only general views are never deleted** — general views are live-authored (they may carry user customisations the bundle does not know about). The operator must delete unwanted views explicitly. Overwrite publish never adds or deletes a general view either, but it prunes each one to the new doctype shape (a dropped field's column goes — see [`draft-domains.md`](draft-domains.md) → DocumentView reconciliation).

### Side effects

Every mutation runs the same side effects as `Domain::Copy.upsert_doctype_definition` and `Document::Copy.deep_copy`:

- `Event::Publisher.enqueue` (event: `created` / `updated` / `registered`)
- `Index::Manager.sync` for new and updated doctype definitions
- `Doctype::DefinitionStore.invalidate` after each doctype upsert

The doctype and view-child writes are raw mutations, so they stage the projection GUCs themselves (`Document::ProjectionGucs.set_all` — from the stored `core.DocType` definition for `core.DocType` rows, never from the bundled definition being written; the create branch shares `Domain::Copy.upsert_doctype_definition` with publish, and the merge branch stages from `DefinitionStore.fetch(txn, "core.DocType")` — from the target view doctype's stored definition for `core.DocumentView` / `core.CollectionView` rows; the no-definition branch stages empty GUCs). An unstaged GUC stores NULL derived columns and the row then matches nothing on `filters[search]`.

`Index::Manager.sync` runs synchronously in the CLI (`Facet::Index::Manager.synchronous = true` at the top of `CLI.run_export` / `run_import`).

All import-authored mutations use the actioner id `"system:import"` by default so they are distinguishable from `system:publish` and `system:migration` in the audit log. The package installer and upgrade pass their own stamp — `system:package` — through `Import.call`'s `actioner_id`, so the writes a package install or upgrade lands stay distinguishable from a plain import (see [`packages.md`](packages.md) → Install service).

---

## Document data

When the bundle was exported with `--with-documents`, every document of every user doctype in the source domain is replayed on the target as a `create` mutation with `actioner_id = "system:import"`. The `core` domain is never captured as documents — its definition rows (`core.Domain`, `core.DocType`, `core.DocumentView`, `core.CollectionView`) are already carried as definition entries.

### Bulk document import (fresh CLI import)

The CLI's `--with-documents` import on a **fresh target** routes the documents through `Domain::Portable::BulkDocuments` — a two-phase path that keeps memory flat and transactions short at any row count (1M rows is the design target, 10M the stretch):

**Phase A — validate, no document writes.** One transaction applies the definitions (the same fresh-branch pass the plain import runs: domain, doctypes, views, role templates, indexes) and then streams every bundled row through the gate battery: `--into` rewrite, the row byte limit, defaults/normalize/`Document::Validation` (`validate_document_schema!`), the authoring gate, the secret-leaf shape check, and in-bundle duplicate detection per unique field in the transaction-scoped temporary table. Phase A writes no document and retains no growing duplicate set in the Crystal heap. The first refusal raises, rolls the definitions back with it, and the caller receives the same error shape as the plain path: file, line, field, `details`. The transaction commits only once every row has passed — a refusal here is truly all-or-nothing.

**Phase B — write in chunks.** Every row- and byte-bounded chunk (defaults: 5,000 rows and 16,777,216 bytes) commits through one set-based statement: a single `INSERT INTO mutations SELECT … FROM unnest(...)` per chunk (see *Set-based ingest* below). Prepared argument bytes count too. When derived values make a prepared chunk too large, the writer splits it in order and commits each smaller chunk separately. One row over the hard limit fails with a named error. The per-row work before the write runs the same gates again (deterministic — the same battery Phase A ran), plus `Replication::SyncPull` (replica values) and `Secrets::Adoption`; the reference labels resolve in one batched query per target doctype per chunk (a recording render collects the tokens, one query fetches the labels — never one query per row). A fresh domain holds nothing, so there is no per-row existence probe.

A chunk commits on its own, so the longest transaction a bulk import pins is one chunk (about a second at the default 5,000 rows), not the whole import. Events: per-document creates enqueue no events on either path — the bulk path keeps it that way. Each committed chunk logs its duration at debug level, so an operator can observe the longest pinned transaction.

**Failure in Phase B** (a `23505` race, a database error, a crash): the domain stays, with the rows committed so far. The CLI prints the last committed row (file, line, qualified id) and exits non-zero. `domain:import --resume` re-runs Phase A against the standing definitions, then Phase B skips the already-committed ids one chunk at a time (one `SELECT id … WHERE id = ANY($1)` per chunk, not per row) — the end state equals a clean run. `--drop-on-failure` calls `Domain::Drop` instead; the dropped domain's mutation rows stay in the log (see *Atomicity*).

**Merge branch and every other caller** (`Domain::Publish`, `Package::Install`, `Package::Upgrade`) stay on the single-transaction per-row path — those flows need all-or-nothing. A merge import that carries documents is capped at `import_export.max_import_rows` (default 100,000); above the cap it refuses with a `422` pointing at a fresh import.

`scripts/bench-portable-documents.cr` measures the path end to end against the dev database: it seeds a `benchsrc` domain with N Items (a unique string field) and N Notes (a reference field read by the `display_name` template, an owned child), streams an export, bulk-imports it into `benchdst`, and reports wall time, rows/s, the process peak RSS, and the peak single-chunk transaction duration. Run it before and after any change to the bulk path.

### Document write path (single-transaction path)

For each bundled document the import:

1. Splits the qualified doctype id (`{domain}.{doctype}`) into its `domain` / `doc_type` segments.
2. Stages the projection GUCs (`Document::ProjectionGucs.set_all`) by fetching the doctype definition from `DefinitionStore` — same code path as `Document::Create`. Falls back to `ProjectionGucs.clear_all` when the definition is unparseable (e.g. `core.Domain` grants with `type: any`).
3. Writes the row via `Mutation::Client.create` with `actioner_id: "system:import"`.

Before step 2 the import calls `Replication::SyncPull.call` on the staged content when the definition declares replicate fields — same semantics as `Document::Create` — so bundled rows land with their replica values already pulled. The pull is best-effort within the import transaction: a source document that has not landed yet (e.g. a cross-bundle reference resolved later in the batch) leaves the replica null, mirroring the create path on a missing source.

The doctype definitions are created **before** the documents so every `DefinitionStore.fetch` in step 2 resolves within the import transaction.

### Rewrite rules under `--into`

When the bundle's source domain is renamed to `target` during import, every `{source}.`-prefixed value is rewritten to `{target}.`. This applies to:

- The document id (e.g. `crm.Company.1` → `target.Company.1`).
- Every string scalar inside `content` that starts with `{source}.` — most importantly cross-doctype `reference` tokens (e.g. `owner_id: "iam.Account.acc_admin"` on an `hr` bundle imported `--into hr2`).
- The `meta.parent_id` link to a parent document when it carries the qualified id.

The rewrite is by **domain segment**, not by string prefix: the leading segment is matched against the source domain exactly (so a value like `crm.crm` is never turned into `target.crm`). Free-form ids (`exp_a1`, `cand_01HZX9Q2`) that do not start with `{source}.` are left untouched.

References to doctypes outside the bundle (e.g. an `iam.*` reference inside an `hr` bundle imported `--into hr2`) are NOT rewritten — the reference target did not move. Cross-domain reference integrity is never enforced (see *Cross-domain references* below).

### Post-commit display_name and search backfill

A doctype whose `display_name` template contains at least one `$<field>` token naming a `reference` field may have stored the type-label fallback at write time if the referenced doctype was created later in the same transaction. After a successful document import, the import recomputes `display_name` for every such doctype and UPDATEs rows whose stored value drifted — `Domain::Portable::Import#refresh_reference_display_names` mirrors the post-commit backfill `Document::Create` would have run if every reference target already existed. When the doctype declares no `search` template, the same UPDATE also refreshes the `search` corpus from the new label — the fallback corpus is the folded `display_name` (see [`search.md`](search.md) → Which doctypes join search). A doctype with a `search` template keeps its stored corpus; the import does not re-render templated corpora on this path. Only runs when at least one document was created; a definition-only import never enters this branch.

The scan reads the doctype's rows in keyset batches (`BACKFILL_BATCH = 5,000` rows per batch, ordered by id), so a million-row doctype never loads its corpus into memory. Each batch runs the same two-pass render the bulk writer uses per chunk: a recording pass collects the reference tokens, one query per target doctype fetches the stored labels, and the second render computes the final values. A batch that changes no row issues no UPDATE.

### Set-based ingest

Migration `0017_bulk_projection_columns.sql` gives `mutations` three nullable columns — `projection_search text`, `projection_links jsonb`, `projection_display_name varchar(255)`. The projection create trigger (`projection_from_create`) prefers a non-null column value and falls back to the transaction GUCs when the column is NULL, so every existing writer (HTTP writes, the per-row import path, compaction snapshots, rollbacks — everything that stages `harness.mutation_*` GUCs) keeps its behavior unchanged. Three typed columns over a jsonb sidecar key: the trigger's reads stay direct (no jsonb extraction on the hot path), the NULL sentinel is explicit, and `display_name` reuses the projections column width (255) for the same truncation guarantee. The bulk writer is the only writer that fills the columns.

The columns remove the coupling that pinned the bulk import to one statement per row: the trigger reads `display_name`/`search`/`links` from transaction-local GUCs, and a GUC cannot vary per row inside one multi-row INSERT. With the values carried per row, Phase B writes each chunk as a single `INSERT INTO mutations SELECT … FROM unnest($4::text[], …)` — the mutation rows build from per-row arrays in the driver, and PostgreSQL expands them in one round trip. The set-based path does not use `harness.bypass_projection_triggers` to write projections directly: the trigger stays the only projection writer, so the two paths cannot drift. (A `COPY`-into-staging variant was measured at the same per-row cost as `unnest` and was not taken.)

The columns are intentionally nullable and carry no default — a row with all three NULL is an ordinary GUC-staged mutation. The projections a chunk produces are byte-identical to the per-row path's (a spec asserts this for the bench doctypes, timestamps aside). One consequence of the set-based form: the chunk's rows share one `emitted_at`, because `now()` is transaction-scoped — the same value the per-row path produced inside one chunk transaction.

### Idempotency

Document creation on import is idempotent: a row whose `(domain, doc_type, id)` already exists on the target (non-deleted) is skipped. Re-importing an identical bundle with `--merge` produces no new mutations. Document updates on merge are **out of scope** — the operator should `db_reset` and re-import to refresh data.

On the bulk path the same rule drives `--resume`: Phase B skips the ids that already committed (one batched query per chunk) and writes only the missing rows. A failed bulk import plus `--resume` ends in the same state as a clean run. The bulk path needs no per-row existence check on a fresh target — nothing can exist there until Phase B writes it.

---

## Cross-domain references

**Cross-domain reference integrity is never enforced.** A bundled doctype's `references` array may target a doctype that does not exist on the importing instance (e.g. an `iam` reference on a freshly-cloned `crm` bundle before `iam` itself is imported). This is by design — Facet documents may reference objects that do not exist; the resolver surfaces them as unresolved links at read time. The import does not validate `references` targets and does not block a bundle that references a missing doctype.

A **document row** is checked for schema shape but not for reference existence, for the same reason: a domain may be imported in several parts, so a row may name a target that lands in a later bundle. `Import` runs the write door's structural pass on every row — defaults, normalization, and `Document::Validation` (required, unknown, server-owned and type checks, enum membership included) — and skips `Document::ReferenceCheck`. A row with an enum value outside the declared set, an undeclared field, or a missing required field is refused with `422` naming the row; a dangling reference lands and resolves as an unresolved link, exactly like any other forward reference.

---

## Defence in depth

- `Export.call` refuses a `draft = true` domain at export time (422).
- `Import.call` re-checks the bundled `core.Domain` content's `draft` field at import time (422), so a hand-crafted bundle cannot resurrect a draft.
- The bundle format version is checked on read. An unknown future version is rejected with `Archive::Error` rather than silently loaded.
- Tar and zip expansion stay inside the shared entry and byte budgets. Metadata and document entries have independent byte caps.
- Every parsed route or job bundle closes on success and on failure. Failed spool copies leave no partial tempfile.

---

## Relationship to other concerns

- [`draft-domains.md`](draft-domains.md) — Drafts (`draft = true`) are throwaway by design and never portable. Publish a draft to a live domain first, then export the live domain.
- [`collection-view.md`](collection-view.md) — General vs Personal CollectionView distinction drives what the bundle captures.
- [`doctype-system.md`](doctype-system.md) — The version gate and `$force` semantics mirror `Doctype::Update`'s behaviour.
- [`cli.md`](cli.md) — `domain:export` and `domain:import` CLI entry points.
- [`rbac.md`](rbac.md) — Role templates and composition; the `source` lineage stamp the bundle import writes.
- [`dev-domain-watcher.md`](dev-domain-watcher.md) — The dev watcher syncs folder bundles, role templates included, through the same `Import.call`.
- [`shared/fixtures.md`](../shared/fixtures.md) — The `data/fixtures/` directory IS this bundle format; `scripts/import-fixtures` runs `domain:import` across every fixture bundle in dependency order (`production` before `iam` — the import authoring gate validates bundled role scopes against registered doctypes).
