# Plan — Role templates travel in domain bundles

Status: **draft — merge rule and watcher support agreed 2026-12-08; the
rest is proposed for review.** Amended 2026-12-08 after the comparison
against the marketplace v1 plan (§8): the `except[]` rewrite surface,
the hand-edit drift refusal, and the shared-gate identity parameter.
Verified against the tree on 2026-12-08.
This plan extends [`../backend/portable-domains.md`](../backend/portable-domains.md)
(the bundle format, export, import) and
[`../backend/rbac.md`](../backend/rbac.md) → *Role templates and
composition* (the `source` stamp, propagation). It completes what the
0.2.7 `source {package, version}` field was written for: "domains
already move as bundles, the rights that govern them can move with
them".

---

## 1. Summary

A portable-domain bundle gains a first-class `role_templates/` section.

- **Export** captures every `iam.RoleTemplate` whose permission lines
  govern the source domain's doctypes.
- **Import** lands them in the target instance's `iam` domain under a
  **package-lineage merge rule**: create when absent; no-op when the
  content is unchanged; update and re-merge every composed role when
  the package matches and the content differs; refuse when the name is
  held by another lineage.
- **The version is a content hash.** Same content ⇒ same version, so
  "same package, different version" behaves exactly as agreed, and a
  re-import is idempotent with no hand-bumping. The hash doubles as the
  hand-edit detector: a template modified in the app since the last
  import refuses the merge instead of being overwritten.
- **The gate is marketplace-ready.** It takes an optional package
  identity, so the future package installer reuses it unchanged (§8).
- **The dev watcher gets this for free.** `Dev::DomainWatcher.sync_child`
  calls the same `Portable::Import.call`, so a folder-authored app
  ships its templates, and a template file edit re-merges the composed
  roles on the next sync cycle.

Templates are the safe unit to move: they are inert until a role
references them, and they carry no role powers (no level, no
connectivity, no assistant budget). Composed roles and accounts stay
instance-local; the receiving admin composes roles from the imported
templates.

## 2. Current state

| Concern | Today | Where |
|---|---|---|
| Bundle contents | `core.Domain`, the domain's `core.DocType` rows, owned `core.DocumentView`s, general `core.CollectionView`s; documents opt-in (`--with-documents`) | `src/domain/portable/export.cr` |
| Role templates in bundles | **Stuck.** They live in the `iam` domain, so a `crm` bundle carries no rights. The only path that moves one is `domain:export iam --with-documents`, which ships all iam rows as plain documents | `export.cr` (`fetch_documents` has no per-doctype filter) |
| Import authoring gate | Special-cases `iam.Roles` (runs `RBAC::Validator.validate_permissions_for`) but not `iam.RoleTemplate` | `src/domain/portable/import/authoring.cr` L109 |
| `source {package, version}` | Declared on `iam.RoleTemplate`, documented as "set by the package importer" — **no importer sets it yet** | `data/seeds/iam.RoleTemplate/definition.yml` |
| Propagation | A template update re-merges every composed role in one transaction, `cause_parent` bound | `src/document/role_template_propagation.cr` |
| Content compare | Canonical-JSON equality, key-order-insensitive | `src/domain/portable/import/canonical_json.cr` |
| Watcher | Teardown + fresh `Portable::Import.call` in one transaction, per changed child; dev-only | `src/dev/domain_watcher.cr` |

## 3. Bundle layout

```
{domain}.facet-domain/
├── bundle.yml
├── domain.yml
├── doctypes/ …
├── views/ …
├── role_templates/          # NEW — only when the export captured any
│   └── {name}.yml           # { content, meta } — one iam.RoleTemplate row
└── documents/ …             # unchanged, opt-in
```

- **Additive.** `format_version` stays `2` — the bump rule is "breaking
  change to the on-disk layout only". A bundle without the directory
  reads as an empty set; an older reader never sees the directory at
  all.
- Entry shape = the same `{content, meta}` mapping every other section
  writes. No script externalization — templates carry no Lua.
- The file basename is the template `name`; the projection id is the
  named form `iam.RoleTemplate.<name>`.

## 4. Export — selection and counts

`Export.call` gains a `role_templates` capture:

- **Selection rule.** A template qualifies when at least one
  `permissions[].on` path names the source domain — leading segment
  match, the same path grammar `Domain::Check.check_template_paths`
  walks (`crm.Deal`, `crm.Deal.Child`, `crm.*`). A template whose only
  lines are `*.*` does **not** qualify: an `*.*` line is instance-level
  (an admin template), not a right that governs one domain.
- **Ordering.** Rows come back ordered by id for a stable bundle.
- **Double-ship guard.** When the source domain is `iam` itself,
  `iam.RoleTemplate` rows are excluded from `documents/` — the
  dedicated section carries them, the same rule that keeps `core.*`
  definition rows out of the document set.
- **Counts.** `Export::Result` gains `role_template_count`. The CLI
  export summary prints one line (`src/domain/portable/cli.cr`,
  `print_export_summary`); `ExportJob.result_json`, `emit_success`, and
  the completion notification carry the count
  (`src/domain/portable/export_job.cr`).

Carried rows keep their stored `content` verbatim — including any
existing `source` stamp (the importer on the far side decides what to
do with it; see §5). `meta` is carried but `parent_id` is dropped —
aggregate roots have none.

## 5. Import — the package-lineage gate

One new pass, `apply_role_templates`, called by **both** import
branches (fresh and `--merge`): templates are instance-global, so the
branch split that governs doctypes does not apply. The pass runs after
the doctypes land (the authoring gate resolves scope aliases against
registered doctypes — the same ordering constraint the iam fixture
bundle already documents: `production` before `iam`) and before the
documents pass.

For each `role_templates/{name}.yml`:

| Target `iam.RoleTemplate.<name>` | Behaviour |
|---|---|
| Absent | **Create.** Stamp `source` from the bundle (below). |
| Present, `source.package` = bundle package, content identical | **No-op.** No mutation, no event. |
| Present, same package, content differs, and the stored hash version does not match the current content | Refuse `422 template_modified` — the template was hand-edited in the app since the last import; a merge would silently overwrite the edit. The operator discards the edit or detaches and deletes by hand (below). |
| Present, `source.package` = bundle package, content differs (no drift) | **Merge.** Update content, refresh `source.version`, then propagate (below). |
| Present, no `source` (authored in the app) | Refuse `422` — the name is held by a hand-authored template; the admin detaches, renames, or deletes first. |
| Present, `source.package` different | Refuse `422` — forked or colliding lineage; a human decides. |

The comparison is **content, not the stored version string**: strip
`source` from both sides, normalize the bundled content through the
definition (defaults + `Document::Normalize`), and compare with the
existing `content_identical?`. The `version` field then stays a
human-readable change token, not the gate.

**The version value** is the first 12 hex chars of the SHA-256 of the
canonical JSON of the content minus `source` — computed with the
existing `canonical_json` helper. Same content ⇒ same version; a
changed template changes its own version by re-export. The drift
self-check reads the stored version only when it is hash-shaped; a
non-hash version (a future package semver stamp) skips the self-check —
that path owns its drift through its own fingerprints (§8).

**Stamping.**

- The identity comes from the bundle by default:
  `source = {package: bundle.source_domain, version: hash}`. The
  package is the **bundle's** `source_domain` read before `--into`
  renaming — the lineage is the bundle, not the landing name.
- `Import.call` gains an optional explicit identity
  (`{package, version}`). The future package installer passes the
  manifest identity there; every other rule of this gate — lineage
  refusal, no-op, propagation, never-delete — stays identical. One
  gate, one stamper (§8).
- On merge: `source.package` stays (the original lineage never
  changes); `source.version` is refreshed (to the new hash on the
  default path, to the caller's version on the explicit path).
- A `source` carried inside the bundle is **always ignored** — stripped
  before the hash and the compare, never written. Lineage is decided by
  the bundle that lands the row, never by a value riding in it.

**Rewrite under `--into`.** When the import renames the domain, every
`permissions[].on` path, every `permissions[].except[]` path, and every
`visible_tags` map key with the leading `{source}.` segment is
rewritten to `{target}.` — the shared `rewrite_leading_segment`
primitive. `except[]` carries doctype paths exactly like `on` does; a
missed `except` entry would leave the renamed line excluding a target
that no longer exists. Without the rewrite the imported templates
govern a domain name that no longer exists and every line goes
dangling (`Domain::Check` would warn `dangling_template_path`).

**Row gates.** The row goes through the same battery a bundled document
row goes through (`create_document`'s pipeline): the authoring gate —
`validate_document_authoring!` gains the
`{domain, doc_type} == {"iam", "RoleTemplate"}` branch, running
`RBAC::Validator.validate_permissions_for` exactly like the
`iam.Roles` branch — then the schema pass, the unique-constraint check
(the seed declares `name` unique), and the projection GUC staging.
`visible_tags` has only the advisory `validate_tags` (warn-level) — not
part of the hard gate; noted in the docs.

**Propagation.** On a merge update, after `Mutation::Client.update`
writes the template row, the import calls
`Document::RoleTemplatePropagation.call(txn, doc_id, mutation_id,
trace, RBAC::AuthContext.system)`. Every composed role referencing the
template re-merges inside the import transaction; each role write
carries `cause_parent` → the template mutation → the import, so the
audit chain reads "this role changed because the bundle landed". The
System context is the bypass tier the CLI already operates under — an
import-driven re-merge must not fail on the operator's own level being
below the template ceiling.

**Never delete.** A template that leaves the bundle stays on the
target. The import result reports what it did, not what it removed;
deletion stays manual and `409 template_in_use` keeps protecting
referenced rows.

**Refusal shape.** Refusals raise `ImportError` with the established
message convention, naming the bundle file:
`Bundle document 'iam.RoleTemplate.sales_rep' from role_templates/sales_rep.yml: …`.
The whole import rolls back — no partial template set.

**Counters.** `Import::Result` gains `role_templates_created`,
`role_templates_updated`, `role_templates_unchanged`, and
`roles_remerged`. The CLI import summary prints them; the HTTP import
job result carries them; the watcher's one-line summary picks them up
automatically.

## 6. The dev watcher

No watcher code changes — the behaviour falls out of the shared import:

| Folder event | Watcher cycle |
|---|---|
| Bundle with `role_templates/` synced for the first time | Templates created in `iam`, stamped with the folder bundle's `source_domain`. |
| Next sync, templates unchanged | No-op — no mutation spam on every poll. |
| Template file edited | Fingerprint changes → sync merges → propagation re-merges the composed roles inside the same teardown+import transaction → `fanout:iam.Roles:*` eviction hits live sessions after the post-sync `Event::Publisher.flush`. The dev loop gets live role updates from a file save. |
| Template hand-edited in the app | The next sync **overrides** the `template_modified` refusal — in the dev loop the folder is the authority, the same consent line that lets every cycle replace definitions. The sync stamps the folder content and re-merges. The refusal stays strict on the CLI/HTTP path. |
| Template removed from the bundle | Left in place (never delete). `Domain::Check` keeps it visible. |
| Domain folder renamed | The gate sees a different package and refuses `422` → the sync fails with a clear message. Accepted: renaming the app is a lineage change. |

Properties worth restating:

- The watcher tears down the **managed domain only** — `iam` is never
  touched, so templates and role compositions survive every cycle in
  both `preserve` and `discard` modes.
- A failed propagated write rolls the whole cycle back; the domain
  keeps its previous state. The existing failure report covers it.
- The watcher is dev-only (boot refuses in `production`), so this path
  never runs against a deployed instance.

## 7. Decisions

Agreed with the user on 2026-12-08: the merge rule (D3 core) and
watcher support (§6). The rest is proposed — confirm in review.

| # | Decision | Status |
|---|---|---|
| D1 | Selection = permission lines naming the source domain; `*.*`-only templates do not travel; `visible_tags` keys do not qualify on their own | proposed |
| D2 | Templates always travel — no export flag; they are definition-like, not user data | proposed |
| D3 | Package-lineage gate: same `source.package` + different content ⇒ merge; content compare (hash versions) instead of a stored-version compare; no direction check — a narrowing merge is allowed and visible in the report | core agreed; hash formulation proposed |
| D4 | Stamps on create only; merge refreshes `version`, keeps `package`; a carried `source` is always ignored | proposed |
| D5 | Never auto-delete on import | proposed |
| D6 | `--into` rewrites `permissions[].on`, `permissions[].except[]`, and `visible_tags` keys | proposed |
| D7 | Propagation under `AuthContext.system` with the full cause chain | proposed |
| D8 | No frontend change — the templates admin surface already renders `source` | proposed |
| D9 | Hand-edit guard: a stored hash version that no longer matches the current content refuses with `422 template_modified`; the watcher sync overrides it (folder is the authority); a non-hash version skips the self-check | proposed |
| D10 | One carrier (the domain bundle; the marketplace envelope adds no template section) and one gate (`Import.call` gains an optional package identity; plain imports derive it, the package installer passes the manifest identity) | proposed |

Out of scope: moving roles or accounts (instance-local by design); a
semver vocabulary and a decrease refusal (they belong to the
marketplace v1 plan — the `source.version` field carries either
vocabulary, because the gate compares content, never the version
string); re-pointing the iam fixture bundle's `production_editor` role
at a template.

## 8. Relation to the marketplace v1 plan

The marketplace v1 plan (draft 2026-12-08, not yet filed under
`doc/plans/`) builds an installable-package system on top of the
portable import: a `package.yml` envelope, a multi-domain atomic
install, drift fingerprints, a signed registry. This plan is its
prerequisite slice — the marketplace inherits the template gate instead
of writing its own. The points settled in the comparison:

- **One carrier — the domain bundle.** The marketplace plan drafts a
  top-level `role_templates/` section in the package envelope. Dropped:
  if templates rode only in the envelope, plain bundle imports (the dev
  watcher, the fixtures, `domain:import`) would carry nothing. With
  this plan the envelope's domain bundles already carry their governing
  templates, and `package:build` assembles around them. Build rule: a
  template goes into exactly one bundle of the package; a template
  whose lines name two domains of one package is a build error — the
  author splits it.
- **One gate — the identity parameter.** The marketplace plan's install
  step 4 ("create each template with `source: {package, version}`")
  shrinks to passing the manifest identity into `Import.call`. Without
  it the installer would re-stamp over the import's stamp and fork the
  merge rules. A useful property falls out: after a package install, a
  raw vendor bundle of the same domain arrives with a different lineage
  and is refused — the curated package and the raw export are different
  vehicles, and refusing is correct.
- **Two drift mechanisms, one rule shape.** The plain path self-guards:
  the stored hash version *is* the content fingerprint of the last
  import (`template_modified`, D9) — no extra storage. The package path
  stores fingerprints per surface in `core.InstalledPackage`, because a
  semver stamp does not pin content. The gate skips the hash self-check
  for non-hash versions, so the two mechanisms never collide.
- **Marketplace plan revisions once this lands.** Its F3 row ("the
  bundle carries no role templates") narrows to roles, apps, and
  `core.DomainGrant` rows; its §4.3 rewrite table is already covered by
  D6 (and this plan adopts its `except[]` catch); its upgrade row for
  templates ("update in place → normal propagation") is the merge case
  of this gate.
- **Sequencing.** Land this plan first. Marketplace P0–P3 (envelope,
  install service, plan route, signature) then reuse the gate as is;
  marketplace P4 (fingerprints, relaxed multi-gap version gate, domain
  reconcile) builds beside it. The uninstall flow works against the
  never-delete rule without change — it is an explicit operator action;
  its plan screen should list the roles a detach-and-delete turns
  custom (the impact data exists).

## 9. Phases

0. **Archive layer.** `Archive::Bundle` gains the `role_templates`
   entries; the writer emits `role_templates/{name}.yml`; the reader
   tolerates the directory's absence on both sides. Round-trip spec.
   `make check` green.
1. **Export.** Selection helper, `iam` double-ship exclusion,
   `role_template_count` through `Export::Result`, CLI line, and the
   export job surfaces. Export specs.
2. **Import.** `apply_role_templates` (gate, stamping, rewrite,
   propagation, drift refusal, identity parameter), the authoring-gate
   branch, counters through `Import::Result`, CLI and HTTP job
   surfaces. Import specs. Each phase runs its isolated specs first
   (`crystal spec spec/domain/portable/…`), `make check` after.
3. **Finalize.** Watcher spec proves the cycle behaviour; then
   `make test` (full suite, once) and `bin/ameba` clean; docs below;
   CHANGELOG entry at release time; retire this plan into the docs it
   produced.

## 10. Files touched

| File | Change |
|---|---|
| `src/domain/portable/archive/bundle.cr` | `Bundle` gains the `role_templates` entries; a `RoleTemplateEntry` record (name + entry) |
| `src/domain/portable/archive/writer.cr` | `write_directory` emits `role_templates/` |
| `src/domain/portable/archive/reader.cr` | `read_directory` reads it; absent directory ⇒ empty |
| `src/domain/portable/export.cr` | Selection capture, `iam` documents exclusion, `Result` count |
| `src/domain/portable/export_job.cr` | Count in `result_json` / `emit_success` / notification |
| `src/domain/portable/import.cr` | `apply_role_templates` in both branches, `Stats` + `Result` counters, version hash helper, identity + drift-override parameters on `Import.call` |
| `src/domain/portable/import/authoring.cr` | `validate_document_authoring!` gains the `iam.RoleTemplate` branch |
| `src/domain/portable/import/rewrite.cr` | Template line (`on`, `except[]`) and tag-key rewrite helper |
| `src/domain/portable/cli.cr` | Export and import summary lines |
| `spec/domain/portable/archive_spec.cr` | Layout round-trip, absent-directory tolerance |
| `spec/domain/portable/import_export_spec.cr` | Selection, create/no-op/merge/refuse matrix, `template_modified` refusal, `--into` rewrite (`on`, `except[]`, tag keys), never-delete, propagation |
| `spec/domain/portable/import_authoring_spec.cr` | The template permissions gate |
| `spec/dev/domain_watcher_spec.cr` | Sync applies templates; edit merges; removal keeps |
| `doc/backend/portable-domains.md` | Layout tree, "What the bundle contains" row, a new "Role templates" section, format-history note (no bump) |
| `doc/backend/rbac.md` | Role templates: the `source` stamp, the package gate, import-driven propagation |
| `doc/backend/cli.md` | `domain:export` wording — the bundle now also carries governing role templates |

## 11. Risks

| Risk | Mitigation |
|---|---|
| An imported template could widen roles on the target without a human looking | The lineage gate refuses foreign names; the operator chose the bundle (bundles already carry arbitrary Lua); the impact preview endpoint exists for interactive checks; the cause chain names the import in the audit log |
| Import-order surprise — a template lands while its doctype bundle is still on another instance | Same documented rule role rows already live under: import the doctype bundle first; the gate refuses with a named `422` otherwise |
| Seed-definition drift between instances (an older instance lacks a template field) | The schema gate validates against the live `iam.RoleTemplate` definition and refuses the row before anything lands |
| The drift self-check false-positives after a Facet release changes the `iam.RoleTemplate` seed definition (normalization rules move under a stored row) | The refusal is fail-safe — it blocks an update and names the template; the operator re-imports after confirming. Watcher syncs override it by design |
