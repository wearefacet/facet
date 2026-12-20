# Links — document-to-document back-references

**Files:** `src/document/links.cr`, `src/document/backrefs.cr`, `src/document/uri.cr`, `db/migrations/0001_document_store.sql`, `db/migrations/0014_document_links.sql`

Every projection row carries a `links` column: a JSON array of canonical `urn:facet:…` URN strings referencing documents that this document points to. It enables the inverse query "which documents reference document *X?*" through a normalized `document_links` table kept in sync with it.

The `links` value is **precomputed in Crystal** from the post-mutation document content and handed to the PL/pgSQL mutation trigger through a transaction-local GUC. The trigger only stores the array — no URN parsing or markdown scanning happens in SQL.

---

## Sources

`Document::Links.extract_from_content(content, definition)` walks the doctype's field schema and collects URNs from two field types; everything else (`string`, `integer`, `enum`, `datetime`, `money`, `boolean`, `object` with no reference children, `child`, computed `data`) contributes nothing.

| `type_name` | Contribution |
|---|---|
| `reference` | The string value (or each string in an array, when `collection: true`) is already the dotted path `{domain}.{Doctype}.{id}` (a polymorphic field carries the doctype in the value); the URN is `urn:facet:` + that path via `DocURI.parse`. |
| `longtext` | The body is scanned twice: inline markdown links `[label](url)` whose URL parses as a valid `DocURI` (the dotted URL form `hr.Employee.01AAA` included), plus bare `urn:facet:` tokens anywhere in the text (autolinks, reference definitions, links with a title, labels containing `]`). Non-URN URLs (`https://…`) are silently ignored. |
| `array`, `object` (with `properties`), `dictionary` (with typed values) | Recurse into the nested schema using the same rules. |

The final array is `uniq!`-deduplicated so a reference and a markdown link pointing at the same URN appear only once.

### Longtext parser limits

Two passes cover the realistic forms:

- **Inline links** `[label](url)` — the URL is parsed as a `DocURI`, so both
  the canonical `urn:facet:…` form and the legacy dotted storage form
  (`hr.Employee.01AAA`) are recognized. The URL is the literal substring up
  to the next `)`, so a link title (`[Alice](urn:facet:… "t")`) still parses
  through the bare-token pass below.
- **Bare `urn:facet:` tokens** — every URN-shaped run of characters
  (`[A-Za-z0-9._%@:+-]` — the `@`/`+` carry the email-shaped named ids
  `iam.Account` mints, see [`iam.md`](iam.md) → named-id create), then an
  optional `?state=<alphanumeric>` q-component, is parsed wherever it
  appears: bare mentions in prose, autolinks (`<urn:facet:…>`), reference
  definitions (`[label]: urn:facet:…`), labels containing `]` (no bracket
  balancing needed), and links with a title. A trailing sentence `.` or
  `:` is trimmed before parsing — no real opaque id ends with either (an
  email id cannot either).

Not recognized: dotted-form mentions **without** a link or `urn:` prefix
(`hr.Employee.01AAA` in prose would over-match, so it is out of scope),
escaped delimiters inside the URL, and `URN:FACET:` uppercase (the scheme is
lowercase by RFC 8141 convention).

Artifact URNs (`urn:facet:artifact:<id>`) are deliberately **not** links:
`DocURI` only parses the document form — an artifact is not a document
(see `src/document/artifact_refs.cr`). A longtext that embeds one
therefore contributes to `artifact_references` (prune bookkeeping),
never to `links`. The read path for those rows is the MCP
`list_artifact_refs` tool (`Artifact::Refs`) or the operator listing
`GET /Api/Artifacts/:id/references` — see
[`artifact.md`](artifact.md) → Agent surface.

A prose text that merely *quotes* a URN counts as a reference — the accepted
design trade-off (the scanner must not depend on how the editor writes
labels).

---

## GUC contract with the trigger

```text
GUC name : harness.mutation_links
Scope    : transaction-local (set with set_config(..., true))
Value    : JSON array string, e.g. '["urn:facet:hr.Employee.01AAA"]'
Default  : '[]' when no links are present, OR when the doctype has no
           registered definition (e.g. core.Domain)
```

Three PL/pgSQL trigger functions consume the GUC: `apply_create_mutation`, `apply_update_mutation`, and `apply_snapshot_mutation`. Each does:

```sql
links_value := COALESCE(NULLIF(current_setting('harness.mutation_links', true), '')::jsonb, '[]'::jsonb);
```

…then sets `projections.links = links_value` on the upserted row. The COALESCE+NULLIF guards the fallback path: any caller forgetting to stage the GUC lands an empty array rather than crashing on `''::jsonb`.

`delete` mutations keep `projections.content`/`links`/`search` on the tombstone row until pruned (see [Tombstone content retention](mutation.md#tombstone-content-retention)). The retained `links` value is the pre-delete array, exercised by `spec/mutations/links_spec.cr` ("keeps links on delete").

---

## Call sites

Every high-level service that lands content on a projection sets `Document::Links.set_guc` from its **post-mutation content** immediately before the `Mutation::Client.*` insert, inside the same transaction. The low-level `Mutation::Client` wrappers (`create`, `update`, `snapshot_mutation`) intentionally do not set the GUC — staging it is the service's contract.

| Path | Content passed to `set_guc` | File |
|---|---|---|
| `Document::Create.call` | `final_document` (post-Lua, post-StripWriteOnly) | `src/document/create.cr:281` |
| `Document::Create` (`core.Domain` branch) | GUC set to `"[]"` (no doctype defn) | `src/document/create.cr:324` |
| `Document::Update.call` (PATCH + JsonDiff) | `merged` (post-merge, post-Lua, post-SyncPull, post-restore-explicit-nulls) | `src/document/update.cr:171` |
| `Document::Action.call` | `final_document` (post-Lua action diff applied) | `src/document/action.cr:157` |
| `Document::Migrate.call` | migrated `current_content` | `src/document/migrate.cr:111` |
| `Document::Migrate.write_migration_error_marker` | `projection.content` (preserved stale content) | `src/document/migrate.cr:189` |
| `Audit::Rollback.call` | rolled-back `content` | `src/audit/rollback.cr:213` |
| `Audit::Rollback.call` (missing-defn fallback) | GUC set to `"[]"` | `src/audit/rollback.cr:216` |

Key invariant for `Document::Update`: `links` is recomputed against `merged`, **not** against the JsonDiff. The persisted `mutations.arguments.diff` is the patch only; the link array tracks what `content` will look like after the trigger applies it.

The extraction rules live in code, so a change to the scanner only reaches stored rows when content is rewritten. After tightening the scanner (e.g. the bare-`urn:facet:` token pass), run `facet doctype:reproject` once per affected doctype so existing documents pick up the previously missed URNs.

---

## Indexing

The outbound list lives in `projections.links`. The inverse query reads
`document_links` (`db/migrations/0014_document_links.sql`), one row per
(target, source) pair:

```sql
CREATE TABLE document_links (
  target      text         NOT NULL,
  src_domain  varchar(128) NOT NULL,
  src_doctype varchar(128) NOT NULL,
  src_id      text         NOT NULL,
  PRIMARY KEY (target, src_domain, src_doctype, src_id),
  FOREIGN KEY (src_domain, src_doctype, src_id)
    REFERENCES projections (domain, doc_type, id) ON DELETE CASCADE
);
CREATE INDEX idx_document_links_src ON document_links (src_domain, src_doctype, src_id);
```

`target` leads the primary key, so a backref lookup touches only the rows
that reference the target. `idx_document_links_src` serves the other
direction — the trigger's delete of one source row's links. The foreign key
cascades on a hard delete of a projection row; the application soft-deletes
today, so the cascade is a guard, not a live path.

The former partial GIN index `idx_projections_links_gin` is dropped. It
served one scoped `links @> needle` scan per readable doctype, and
PostgreSQL misestimated the `doctype × links` correlation — a doctype with
no referrer planned to a primary-key walk over the whole doctype.

### Synchronization

One trigger on `projections` keeps the table in sync:

```sql
CREATE TRIGGER trg_sync_document_links
  AFTER INSERT OR UPDATE OF links, deleted_at ON projections
  FOR EACH ROW EXECUTE FUNCTION sync_document_links();
```

On a tombstone (`deleted_at` set) the trigger deletes the source row's link
rows; otherwise it replaces them with the set derived from `NEW.links`. The
`UPDATE OF links, deleted_at` clause limits firing to the updates that can
change the set; a same-value update still runs the delete-and-reinsert,
which keeps the table self-healing (a reproject rebuilds a drifted table
with no special path). The trigger sits on `projections`, not inside the
`projection_from_*` functions, because the write-time coalescing path
(`src/document/coalesce.cr`) bypasses the mutation triggers and advances
the projection with a plain `UPDATE`. Every writer of `links` or
`deleted_at` reaches the table: the mutation triggers, the coalescing
advance, every soft-delete sweep, and `Cron::TombstoneContentPrune`.

A tombstone keeps `projections.links` (payload retention, see
[mutation.md](mutation.md#tombstone-content-retention)) but carries no
`document_links` row — a deleted document is not a live referrer. The
migration backfills the table from the live rows (`deleted_at IS NULL`) in
the same transaction that creates it, under the `ACCESS EXCLUSIVE` lock the
`CREATE TABLE` takes on `projections`.

### Querying back-references

```sql
SELECT projections.id, projections.doc_type, projections.domain, projections.display_name
  FROM document_links l
  JOIN projections
    ON projections.domain = l.src_domain AND projections.doc_type = l.src_doctype AND projections.id = l.src_id
 WHERE l.target = $1 AND l.src_domain = $2 AND l.src_doctype = $3
   AND projections.deleted_at IS NULL;
```

`$1` is the target URN, e.g. `urn:facet:hr.Employee.01AAA`. The per-doctype
list scope clauses follow, AND-composed, starting at placeholder 4.
`projections` stays unaliased because the RBAC scope clauses qualify the
outer row as `projections.…` (the child parent-chain clause reads
`projections.meta->>'parent_id'`).

### Querying back-references over HTTP

`Document::Backrefs` (`src/document/backrefs.cr`) owns the query for every
user-facing surface. `Facet::Document::Backrefs.call(db, auth_context,
domain, doctype, doc_id, limit: 100)` returns
`{items: [Backrefs::Item], target_urn, capped}` or a `Facet::ServiceError`:

1. Target read gate first — `Document::Read.call`. A caller with no read
   grant on the target doctype at all answers `403`; a missing, tombstoned,
   or invisible target raises one non-disclosing `NotFound`.
2. Target URN via `Document::DocURI.from_projection_id`.
3. Referring pairs: `SELECT DISTINCT src_domain, src_doctype FROM
   document_links WHERE target = $1`. This set is internal — never exposed
   with counts.
4. Fan-out over readable `(domain, doctype)` pairs in bounded keyset batches
   (`RBAC::ReadEnforcer.each_readable_doctype`, all domains — backlinks cross
   domains), keeping the enumeration's order and skipping the pairs absent
   from step 3. A doctype with no referrer is never queried. Per pair: the
   join query above with that doctype's `list_where_clauses` AND-composed,
   so a referrer row never leaks past the caller's list visibility. With
   `references_only: true`, a pair whose doctype is a sidecar (an attached
   record such as a comment) or an owned child (`member_of`) is skipped too
   — neither is a cross-reference between independent documents.
5. Stops at `limit`; `capped` reports honestly that the result set reached
   it. Exact-URN match: a `?state=`-pinned link is a distinct reference.
6. Pure read — no mutation, no events.

The MCP tool `get_backrefs` (`src/agent_tools/history.cr`) delegates to the
service with `mcp.max_result_rows` as the limit; the HTTP endpoint
`GET|QUERY /Api/:domain/:doctype/:id/backrefs` (also `src/document/routes.cr`)
delegates with the list-style `items` cap (server max 1000, default 100) and
answers `{ data: [stub rows], meta: { target, total, capped } }`. The HTTP
endpoint also reads `?references_only=true` (or `{"references_only": true}`
on QUERY) and passes it to the service; the MCP tool keeps the full list.
The frontend's backlinks panel sets the flag so the "Referenced by" section
lists only genuine references; the delete-confirmation warning leaves it off
so its dangling-link count stays complete. Both consume it through
`DocumentRef.backrefs()` — see [`../frontend/backlinks.md`](../frontend/backlinks.md).

---

## URN form

`DocURI` (defined in `src/document/uri.cr`) follows RFC 8141. Canonical form — the URN is `urn:facet:` followed by the document's dotted path, the same path a reference field stores in JSONB:

```
urn:facet:{domain}.{Doctype}.{id}[?state={mutation_ulid}]
```

Invariants:

- `domain` matches `^_?[a-z0-9][a-z0-9\-]*$` (lowercase alphanumeric with dashes, may start with `_` for drafts).
- `Doctype` matches `^[A-Z][a-zA-Z0-9]*$` (CamelCase).
- `id` is everything after the second dot, verbatim — the stored `projections.id`. Typically a ULID, but `core.DocType` and `core.Domain` registrations use the qualified `{domain}.{Doctype}` or the bare domain name respectively, `iam.Account` rows use the account's lowercased email (named-id create; `?` stays reserved by the URI grammar), and a seed row may carry a dotted id such as `1`. The path splits on the first two dots only, so an id keeps its own dots.
- Optional `?state={mutation_ulid}` q-component pins the reference to a historical state of the document. For `links` extraction the q-component is preserved verbatim if present (so a link to a historical state and a link to the current state of the same document are **distinct** URNs).

`DocURI.parse` accepts both the canonical URN form and the dotted storage form (`hr.Employee.01J5X…`, `hr.Employee`), so a caller can pass either `meta.uri` or `meta.id`.

---

## Public API

`Facet::Document::Links`

| Method | Description |
|---|---|
| `extract_from_content(content : JSON::Any, definition : Doctype::DoctypeDefinition) : Array(String)` | Walks `definition.fields` recursively, returns deduplicated URN strings. Pure, no DB access. |
| `to_guc_value(urns : Array(String)) : String` | Serializes a URN array as a JSON array string suitable for the GUC. |
| `set_guc(db : DB::Connection, content : JSON::Any, definition : Doctype::DoctypeDefinition) : Nil` | Computes URNs from `content` and stages them on `harness.mutation_links` transaction-locally. Call immediately before the `Mutation::Client.*` insert, alongside `Document::Search.set_guc`. |

`Facet::Document::Backrefs` (`src/document/backrefs.cr`) — see [Querying
back-references over HTTP](#querying-back-references-over-http).

`Facet::Document::DocURI` — see `doc/backend/document.md`.
