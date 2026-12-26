# Packages

**Files:** `src/package.cr` (require root), `src/package/` (`constraint.cr`, `error.cr`, `metadata.cr`, `manifest.cr`, `checksums.cr`, `archive.cr`, `rewrite.cr`, `install.cr`, `install_job.cr`, `signature.cr`, `registry.cr`, `records.cr`, `upgrade.cr`, `upgrade_job.cr`, `uninstall.cr`, `uninstall_job.cr`, `routes.cr`, `config.cr`, `cli.cr`), `src/domain/portable/rewrite.cr`, `src/cli/commands.cr`, `src/config.cr`, `src/main.cr`, `src/http/server.cr`, `src/event.cr`, `data/seeds/core.InstalledPackage/definition.yml`, `frontend/src/lib/packages/packagesClient.ts`, `frontend/src/lib/components/features/configure/InstallPackageDialog.svelte`, `frontend/src/lib/components/features/configure/UpgradePackageDialog.svelte`, `frontend/src/lib/components/features/configure/UninstallPackageDialog.svelte`, `frontend/src/routes/Configure/packages/`

A **package** is a versioned unit an administrator installs into a Facet instance in one action. It is an **envelope around unchanged domain bundles**: `domains/` carries `format_version: 2` portable-domain bundles exactly as `facet domain:export` produced them (see [`portable-domains.md`](portable-domains.md)), and the envelope adds what a bundle deliberately lacks — a manifest, role templates, suggested roles, hosted apps, seed reference data, and a checksum sheet.

The plan (`doc/plans/marketplace-v1.md`) stages the full marketplace concern. What exists today is **P0 through P5**: the package format (the manifest schema, the version-range grammar, the `CHECKSUMS` integrity sheet, the archive reader/writer, the cross-reference validation, the `facet package:build` CLI), the install service (`Facet::Package::Install` — the atomic multi-domain install with rename rewriting, role templates, suggested roles, apps, seed data, and the `core.InstalledPackage` record), the HTTP install surface (the plan and install routes, the `package_install` job, the admin install dialog), the signature and registry layer (`Package::Signature`, `Package::Registry` — detached Ed25519 verification, the signed index fetch, the catalog), the upgrade service (`Package::Upgrade` — fingerprints, drift, partial upgrades), and the uninstall service (`Package::Uninstall`). What remains outside the code is P6 content work: the first catalog packages and the public catalog page on facetapp.tech (the CI signing step lives in the registry's own repository).

---

## Package layout

A package is a `.facet-pkg` file (a zip) or its unpacked directory form:

```text
crm-b2b-1.2.0.facet-pkg/
├── package.yml            # the manifest
├── domains/
│   └── crm.facet-domain/  # unchanged v2 domain bundle
├── role_templates/        # { content, meta } — iam.RoleTemplate entries
├── roles/                 # suggested roles: { name, label, level, template_refs }
├── apps/
│   └── pipeline-board/
│       ├── app.yml        # app.App content minus instance fields
│       └── dist/…         # static build
├── seed/                  # reference data, same shape as a bundle's documents/
├── README.md              # optional — shown by the future catalog
└── CHECKSUMS              # sha256 of every other file
```

The build stages **only** the whitelisted paths above into a clean temp tree before zipping, so stray files in an authoring folder (editor droppings, scratch notes) never enter the archive; the build lists them as "not included".

## The manifest (`package.yml`)

```yaml
format: 1
name: crm-b2b                    # ^[a-z][a-z0-9-]*$
version: 1.2.0                   # strict semver major.minor.patch
title: CRM for B2B
summary: Companies, contacts, deals, pipeline.
publisher: amplitude
license: Apache-2.0
facet: ">=0.3.0 <0.5.0"          # compatible Facet range
provides:
  domains: [crm]                 # at least one — v1 packages are domain carriers
  role_templates: [crm_sales]
  apps: [pipeline-board]
requires:
  domains: [iam]                 # must exist at install, by name
  packages: []                   # must be empty in v1 (no dependency graph)
migrates_from: ">=1.0.0"         # optional — oldest installed version this release upgrades in one step
```

`Manifest.parse` is strict: unknown keys (top level, inside `provides`, inside `requires`) are refused, every name grammar is checked, and `facet` / `migrates_from` must parse under the range grammar below. A domain cannot appear in both `provides.domains` and `requires.domains`. All failures raise `Package::Error` with a message that names the file, the line (for YAML syntax), and the field.

## Version ranges (`Package::Constraint`)

Both `facet` and `migrates_from` use one small grammar: a whitespace- or comma-separated list of comparators. Supported operators are `>=`, `<=`, `>`, `<`, `=`, and the bare form (exact equality). Versions are strict `major.minor.patch` — no pre-release suffix in v1; the registry is first-party and curated, and a richer grammar is a format-bump decision. `Constraint.satisfied?` fails closed: a malformed expression matches nothing.

## `CHECKSUMS` (`Package::Checksums`)

One line per file, `<sha256-hex>` + two spaces + the package-relative path, sorted — coreutils `sha256sum` text format, so an operator can cross-check a package by hand. `CHECKSUMS` never lists itself. `Checksums.verify` collects every problem (missing file, extra file, mismatch) before raising, and `Package::Archive.read` runs it before parsing anything when the tree claims to be a built package. Every tree walk globs dotfiles too (`Checksums::GLOB_MATCH` carries `DotFiles`), so a packaged app's `dist/.well-known/…` is checksummed, zipped, and installed like any other file.

## Reading and validating (`Package::Archive`)

`Archive.read(path)` accepts a directory or a zip (`.facet-pkg`/`.zip` extension or `PK` magic bytes). The ZIP path runs the shared end-record preflight before `Compress::Zip` loads the central directory. The preflight selects the last EOCD signature in the 65,536-byte window and fails closed on an invalid layout. It rejects an over-cap legacy count before ZIP64 resolution. Crystal allocates the entry array from that legacy count. An archive with legacy count `UInt16::MAX` passes this preflight only when `packages.max_entries >= 65,535`, even if the ZIP64 count is smaller. See [`portable-domains.md`](portable-domains.md) → Container handling for the full preflight rules.

The extractor then reads the central-directory entries and checks their count again. Central-directory sizes support STORED entries with data descriptors. Directory payloads are never opened; the extractor only creates the directories. It refuses unsafe entry names (`..`, absolute paths) and duplicate names after normalisation. It finds the package root one level deep at most. The extraction counts the bytes it writes and refuses past `packages.max_bytes` × 10. The count uses the real bytes, not the zip's declared sizes, so a zip bomb hits the cap mid-stream.

Package metadata has a separate per-file cap, `packages.metadata_max_bytes`. This covers `CHECKSUMS`, `package.yml`, `README.md`, package-owned section YAML, and package-owned `!read_file` sidecars. The sidecar handler keeps the same directory jail as the standard handler. Reading is strict about layout: a stray file under `domains/`, an app without `app.yml`, or a YAML entry that does not parse names the offending path. Domain bundles inside `domains/*.facet-domain/` are read by the portable reader itself, and its `Archive::Error` is re-wrapped as `Package::Error` so the package surface raises one error type.

App dist entries use `Archive::DistContent` paths. The installer opens one file at a time and streams it to the artifact uploader. Seed rows use `Archive::SeedSource`; install and upgrade parse one row at a time. The first read pass checks every seed YAML file and discards the parsed row, so malformed input keeps its read-time error.

A zip read owns its extraction directory. The caller must call `Archive::Envelope#close` when it finishes the envelope. The CLI, HTTP routes, and package jobs close it in `ensure` blocks. Read failures remove the extraction directory before they return. Directory reads have no extraction directory to clean.

`Archive.validate(envelope)` cross-references the sections against the manifest and returns a problem list (empty means consistent):

- `domains/` carries exactly the `provides.domains` set, and each bundle's own `source_domain` matches its slot name (the slot is the default target name at install).
- `role_templates/` and `apps/` match their provides lists exactly.
- Each bundled doctype file (`doctypes/{Qualified}.yml`) carries a definition whose `domain` and `doctype` fields agree with its file name. The file name is the identity the import keys the landed row on; a file renamed without a content update would land a row whose id and content disagree, and the app's grants would no longer match the doctype catalogue.
- Every app grant target resolves. A target in a provided domain must be declared by that bundle; a target outside the provided domains must name a `requires.domains` entry. Doctypes in required domains cannot be verified at build time — the write-time authoring gate (`App::GrantsAuthoring`) still checks the grant's shape and action vocabulary at install.
- Suggested roles carry `label` (string), `level` (integer), and `template_refs` that only reference provided templates.
- Every packaged app ships a non-empty `dist/`.
- Seed rows only land in provided domains (`seed/{Domain.Doctype}/…`), and only in doctypes the package's own bundle declares — a row for an undeclared doctype would land raw, under a definition no one describes.

`Archive.read` does structural reading; `validate` judges consistency. The build runs both; `Package::Install` runs the same pair before writing anything.

## Build CLI

```sh
facet package:build <dir> [--output PATH]
```

Validates the manifest, reads every section, runs the cross-reference checks (aborting with the full problem list), stages the clean tree, writes `CHECKSUMS` into the stage, and zips it to `--output` (default `./{name}-{version}.facet-pkg`). The command never writes into the source directory. The build validates structure and consistency only — the plan's test-instance gate (§4.8, the build also running the install plan against an empty test database) is deferred.

---

## Rename rewriting (`Portable::Rewrite` + `Package::Rewrite`)

An install may land a provided domain under a different name (`--into crm=crm2`). Every reference that crosses the domain boundary must follow. The rewriting is by domain segment through one shared single-pass walker (`src/domain/portable/rewrite.cr`) — never by string prefix. `Portable::Import` rewrites the domain bundles' own content exactly as `facet domain:import` does; `Package::Rewrite` (`src/package/rewrite.cr`) covers the envelope's own sections, which the bundle import never sees:

| Surface | What is rewritten |
|---|---|
| Domain bundle | delegated to `Portable::Import` (definitions, views, documents, references) |
| Role template | permission paths and references via `Portable::Rewrite.template_content` |
| App | `grants[].target` only — the one field a rename can break; `assistant_prompt` is free text and stays |
| Seed document | the qualified id and every string leaf of `content` and `meta` |
| Suggested role | nothing — `template_refs` are bare template names |

## Install service (`Facet::Package::Install`)

`Install.call(db, envelope, into:, roles:, actor_id:, caller: nil)` installs a package in **one outer transaction**. Every rejection happens before any write (the verify phase) or inside the transaction — a failed install leaves the instance untouched. A phase answers a refusal with a `Facet::ServiceError`; the transaction block returns it and `with_transaction` rolls back. `caller` carries the driving caller's auth context when one exists (the HTTP route and the job) and gates the role-level ceiling below; `nil` (the CLI, a headless run) skips that gate.

`Install.plan(db, envelope, into:, roles:, caller: nil)` runs the same checks without writing and returns the plan the CLI prints: the domain pairs (`provided → target`), the template, role, and app names, and the seed row count.

The verify phase:

- runs `Archive.validate` — an inconsistent package is refused with its first problem;
- checks the manifest's `facet` range against this build (`Constraint.satisfied?`);
- checks every `requires.domains` name exists on the instance;
- resolves the target names — every provided domain must land under a name no live domain holds (a fresh install never merges), so a collision is a `409` that names the `--into` escape;
- checks every template name the install would land — the package's `role_templates/` plus each domain bundle's — against the live `iam.RoleTemplate` rows: a name held by a hand-authored template or another package refuses `422` at the verify phase, with the same message the write-time lineage gate raises, so the refusal never reaches the job (the row exists at plan time);
- refuses when the package's own `core.InstalledPackage` record still holds a live install — `409` with the upgrade escape named, before anything writes (the record id is the package name, so one live install per package); a record marked `uninstalled` passes and starts the reinstall path below;
- checks the ticked roles exist in the package and are composed — a descriptor with an empty `template_refs` would land as a permissionless custom role;
- when a real caller drives, checks every ticked role's declared level against the caller's active-role level — a role above the caller's reach is a `403` in the standard `RoleAuthority` message shape, and an elected role with no usable level refuses too (fail closed). The system and preview contexts bypass exactly as `authorize_transition` does, so a scheduled or headless install never fails on an absent operator.
- when a real caller drives, refuses a ticked suggested role named `anonymous` or a seed row that targets `iam.Roles.anonymous` unless the caller's active role is at level 100 (`RoleAuthority.anonymous_write_denial`) — the same gate a direct `iam.Roles` write applies.

The install order, and what each phase does:

1. **Domains** — each unchanged bundle goes through `Portable::Import` under its target name, stamped with the package identity (`PackageIdentity`) so role templates carry `source: {package, version}` lineage. The installing caller becomes each domain's first editor (`Domain::Editors.grant` skips non-account actioners, so a headless install leaves no editor — the same as a system-created domain).
2. **Role templates** — rewritten per the map, stamped with the package lineage, and gated: a name held by a hand-authored template or another package is a refusal. Re-installing the same content counts as `unchanged`.
3. **Suggested roles** — the `--roles` ticked subset, created as composed `iam.Roles` documents (the composition derives the rights from the templates). On a reinstall, a live role takes an update, not a create — level and description from the descriptor, never `name`. Its `template_refs` become the ordered union: the package's refs first (package order), then the role's current ones (stored order), duplicates removed. A role a prior uninstall detached re-attaches on the package's refs alone; a role that kept refs an admin added outside the package keeps them and gains the package's refs beside them. The composition re-merges the rights from every ref, the freshly landed templates included.
4. **Apps** — each app is registered `active` with the author's fields (a whitelist — instance fields such as `host` are the operator's), grants rewritten per the map; `dist/` uploads one file at a time into one `app.Deployment`, created at the next revision and activated — the same two-step the deploy route runs. On a reinstall, the disabled app a prior uninstall kept is reactivated instead: its grant set (rewritten per the map, so a renamed reinstall points at the new domains) is patched back and a fresh deployment lands.
5. **Seed data** — one row at a time through the same structural, unique, and secret gates a bundle row takes (the F7 seed refusal stays on the plain domain import route; the package install path is the one place seeds are allowed), rewritten per the map in one pass.
6. **The record** — one `core.InstalledPackage` document (`core.InstalledPackage.{name}`) with one surfaces entry per installed doctype, document view, collection view, role template, and app. A reinstall re-lands it through an update onto the `uninstalled` row: the audit fields refresh, and a stale `upgraded_at` clears (the package is back at its installed version).

**Reinstall.** The package's own `uninstalled` record authorizes adopting the state a prior uninstall kept — the disabled apps, the detached suggested roles, the record row. The app slug does not follow an `--into` rename (the slug is the app's identity; its grants follow the domain rename), and the record id pins the package name — a second live install of one package, renamed or not, refuses `409` at the verify phase.

The installer writes under the actioner id `system:package`, distinguishable in the audit log from `system:import` and `system:publish`. The stamp covers the whole install transaction: the domain-bundle and role-template writes ride the portable import with the stamp passed in (`Import.call`'s `actioner_id`), and the suggested roles, the app registration, and the `core.InstalledPackage` record carry it from the installer's system context. Only the seed rows keep `system:import`. The upgrade service stamps its merge writes the same way.

### Surfaces and fingerprints

Each surfaces entry is `{kind, id, fingerprint}`, fingerprinted from the stored projections — the exact rows an upgrade re-reads. The fingerprint is the first 12 hex chars of the SHA-256 of the surface's canonical JSON — the same convention the role-template version stamp uses. A doctype definition fingerprints its struct-canonical form (the `DoctypeDefinition` round-trip), so the raw bundle content the install stores and the re-serialized content the publish stores hash the same. Role templates fingerprint their content without the `source` stamp (the stamp carries the version, not the governed rights); apps fingerprint their grant set (the part the package owns — instance fields such as `host` change legitimately). The upgrade service recomputes the hashes to detect hand edits.

### The `core.InstalledPackage` record

A seeded doctype in the `core` domain (one document per installed package):

| Field | Notes |
|---|---|
| `name` | the manifest name — the stable identity across versions; unique |
| `package_version` | the installed release's strict semver; the plan's `version` field name is taken — `version` is a reserved `projections` column |
| `publisher` | the manifest publisher, optional |
| `installed_at`, `installed_by` | when, and who (`system` for a CLI install) |
| `upgraded_at` | absent until the first upgrade; a reinstall clears it |
| `domain_map` | `{crm: "crm2"}` — provided name → target name |
| `surfaces` | list of `{kind, id, fingerprint}` |
| `status` | `installed`, `partially_upgraded`, `uninstalled` |

## Install CLI

```sh
facet package:install <path> [--into provided=target,...] [--roles name,...] [--allow-unsigned]
```

`<path>` is a `.facet-pkg` zip or its unpacked directory; `CHECKSUMS` is verified before anything parses. The command prints the plan screen (what will land and under which names), then installs, then prints one summary screen (created / merged domains, template counts, roles, apps and deployments, seed rows, surface count).

A CLI run has no event subscribers, so the event manager is an `InProcessManager` — the post-commit flush drops the enqueued events instead of requiring Redis. Index DDL runs synchronously inside the install transaction, and the background index fibers drain before the pool closes.

The CLI install is synchronous — plan screen, install, summary. Over HTTP the same install runs as a background job (below); the CLI stays the operator path.

## Signatures (`Package::Signature`)

Every package archive carries a **detached Ed25519 signature** beside it: `facet package:sign <archive> --key private.pem` verifies the archive's checksums, then writes `<archive>.sig` holding the base64 signature over the archive's exact bytes. The key is a standard OpenSSL Ed25519 PEM (`openssl genpkey -algorithm ed25519`); the matching public key goes into `packages.trusted_keys` (PEM `SubjectPublicKeyInfo`). Verification reads the `.sig` content, base64-decodes it, and checks it against every trusted key — a signature that verifies under any one of them passes.

The CLI's install and upgrade verify by default (a missing or unverifiable `.sig` aborts; `--allow-unsigned` skips the check for dev and private packages — a directory package cannot carry a detached signature and always needs the flag). The HTTP routes always verify: the caller passes the base64 signature in the `signature` query parameter, and the check runs before the archive parses. `packages.trusted_keys` is the one trust store: `Signature::BUILTIN_KEY` is a literal empty string — no build step injects a key — so an instance trusts exactly the keys the config lists. An organization's private registry signs with its own key, and the operator lists it here; with no trusted key configured, no package verifies.

## Registry and catalog (`Package::Registry`)

The registry is a **static, signed CDN surface**: `index.json` (the package list with, per version, the strict semver, the required `facet` range, the archive sha256, and the download URL), its own detached signature (`index.json.sig`), the package archives, and their `.sig` files. The instance fetches on demand and never caches: one fetch, verify, use, drop. Every client closes on every path.

Archive downloads stream into a tempfile with a fixed-size buffer. SHA-256 and the byte count update for each chunk. The archive cap remains `packages.max_bytes`. The signature check reads the spooled file. A cap, digest, signature, or transport failure deletes the tempfile before the error returns.

The index also spools to a tempfile before signature verification and parsing. Its complete JSON representation is bounded by `packages.registry_index_max_bytes`. Signature and README responses use their own smaller caps. All cap failures keep the registry's `502` mapping.

| Config key | Default | Purpose |
| --- | ---: | --- |
| `packages.max_bytes` | 262144000 | Upload and registry archive bytes |
| `packages.max_entries` | 10000 | Entries in one package zip |
| `packages.metadata_max_bytes` | 1048576 | One package metadata file or sidecar |
| `packages.registry_index_max_bytes` | 4194304 | Registry index response and JSON input |
| `packages.registry_signature_max_bytes` | 65536 | One detached signature response |
| `packages.registry_readme_max_bytes` | 1048576 | One registry README response |

Each entry adds the catalogue metadata the marketplace renders: `readme_url`, `tags`, `license`, `repository`, `site`, the review marker `verified`, and the optional `content` counts (`{domains, role_templates, apps}`) the registry build derives from the manifest. Each version may add its release `date` (YYYY-MM-DD) and a one-line `notes`. Only the identity fields are mandatory — the UI hides what the index does not name, so an older index still works. `Registry.fetch_readme(name)` fetches one entry's README server-side; the browser never talks to the registry.

`packages.registry_url` (empty by default) is the whole concern's on-switch. When it is empty, every `/Api/core/Package/*` route answers `404`, `GET /Api/iam/me` reports `packages.enabled: false`, and the frontend keeps the Configure packages section out of the sidebar, the palette, and the landing candidates while its route guard refuses a typed URL — an instance that never configured a marketplace ships the feature completely inert, so a release that carries the code is a no-op over it. When it is set, every fetch verifies the index signature under the trusted keys (a failure is a `502`, the registry being upstream infrastructure), and a package download verifies against both the index entry's sha256 and the archive's own detached signature. The registry transport must use `https`; plain `http` is accepted only for loopback hosts (`localhost`, `127.0.0.1`, `::1`, `*.localhost`), and any other `http` URL answers `502`.

### Dev mock registry

The repository ships a test registry in `pkgsrc/` (see `pkgsrc/README.md`): the `equipment` package sources (1.0.0 plus a 1.1.0 upgrade fixture), the build scripts, and the test signing keypair (the public half is inlined in `config.dev.yml` → `packages.trusted_keys`). `pkgsrc/scripts/build_registry.sh` builds and signs the archives and the index into `tmp/registry`, and `./scripts/dev` builds it on start when the index is missing. Caddy serves that directory on `http://marketplace.localhost:8787`, which `config.dev.yml` names as `packages.registry_url` in dev. The dev config is the only shipped `registry_url`; every other environment leaves the key unset and the whole concern inert.

## Upgrade service (`Facet::Package::Upgrade`)

`Upgrade.plan(db, envelope)` and `Upgrade.call(db, envelope, actor_id, allow_partial, caller: nil)` merge a new release onto the installed domains — one outer transaction, the same shape as the install. The plan is definition-level (no schema gates run); `call` drives the full merge through the portable import, whose migration gates apply. `caller` carries the driving caller's auth context (the HTTP route and the job) and gates the surface permissions and the template role-authority ceilings; `nil` (the CLI, a headless run) skips those caller gates. A caller must hold **update** on every surface the release updates and **create** on every surface the release adds before anything writes. The preflight covers the top-level surfaces (`core.Domain`, `iam.RoleTemplate`, `app.App`) and every surface inside each domain bundle through `Domain::Portable::Import.authorization_error`: an existing `core.DocType` or `core.DocumentView` row needs **update**, a new row needs **create**, and a removed document view needs **delete**; a general `core.CollectionView` needs **create** or **update**; a bundled document row that is new on the target needs **create** on its target doctype; and each bundled role template needs its **create** or **update** permission plus `RBAC::RoleAuthority.authorize_transition` under the caller's authority ceiling. The envelope's seed rows take the same document preflight (`create` on the seed target doctype when the row is missing). An app-scoped caller is also limited by the app grant: a surface the grant does not cover refuses even when the role holds the permission. A release that ships apps is refused for an app-scoped caller (`caller.app_id` present): the packaged app writes run under the system actor and replace operator-only fields (`grants`, `active_deployment`), so they stay outside the app-scoped field rule (`App::FieldGuard`). The template pass also runs `RBAC::RoleAuthority.authorize_transition` so the upgrade cannot widen a role template past the caller's authority ceiling.

The pre-flight: the `core.InstalledPackage` record must exist and carry the same package name, the new version must be **strictly newer** than the installed one, and it must be reachable through the manifest's `migrates_from` range — the installed version must satisfy it. The `+1` version gate that the plain domain import holds is relaxed in package mode: a multi-gap bump is legal when every intermediate migration exists on the merged doctype. A template name the release adds while a hand-authored row holds it refuses `422` in the plan — the row was never a package surface, so the drift list cannot name it, and the write-time lineage gate would fail the job.

**Drift decides what may change.** Before anything writes, every surface fingerprint stored on the record is recomputed from the live projections (doctypes, document views, collection views, role templates without their `source` stamp, app grant sets). A fingerprint that no longer matches means the surface was customized by hand:

- Without `allow_partial` the whole upgrade refuses (`409`) listing every drifted surface — each entry carries its kind, id, and `modified` / `deleted` state, so the operator can decide without a separate dry run. The HTTP route and the job answer the same refusal.
- With `allow_partial` the drifted surfaces keep their current state: a drifted doctype definition and its views are substituted out of the merge, a drifted template or app is skipped. The record lands `partially_upgraded` and the result carries the skipped surfaces.
- A drifted surface recorded as **deleted** (the projection row is a tombstone) is handled like any drift: without `allow_partial` it refuses; with it, the merge re-creates the definition from the release only when the tombstone is not in the drift set — a deleted view the new release still carries is reported, never silently resurrected against the admin's intent.
- Seed rows targeting a drifted doctype are validated against the kept definition: the plan lists every refusal as a `seed_conflicts` entry, and the job skips those rows with a warning instead of failing mid-merge.

The plan also previews the **template impact** — for every packaged template whose (rewritten) content differs from the live row, the per-role effect a save would produce (`RBAC::RoleTemplateImpact`: lines added and removed, tags, member counts, whether a role widens) — and lists the **removed doctypes**: doctypes the live instance holds under the installed domains that the new release's bundles no longer carry. Removed doctypes are reported as warnings, never deleted (plan §4.4). A domain the new release no longer provides is silently left alone; its absence is a warning on the result.

The seed pass is create-missing only (the install's idempotent rule); a seed row whose target doctype is drifted is skipped with a warning when the kept definition refuses it. The record's surfaces list is recomputed after the merge so skipped surfaces keep their drifted fingerprints.

## Uninstall service (`Package::Uninstall`)

`Uninstall.plan(db, name)` answers what the teardown removes; `Uninstall.call(db, name, actor_id)` runs it in one outer transaction. The transaction opener holds the DDL gate (`Index::Manager.with_ddl_gate_session`, acquired before the transaction opens) — the domain drops run inline `DROP INDEX` inside it, and a background `CREATE INDEX CONCURRENTLY` fiber mid-build on `projections` would otherwise deadlock every unit (see [`workflow.md`](workflow.md) → Index management quirks):

1. **Domains** — `Domain::Drop` per target domain, the full-scope teardown (it refuses while a draft branched from the domain is open).
2. **Role templates** — deleted after the remove resolution runs on every referencing role: one rewrite per role, before any template deletes. A role that keeps refs outside the package sends its remaining `template_refs`, and the compose path re-derives its rights from the remaining templates — the package's rights go. A role whose every ref is a package template detaches: it sends the empty merge as an explicit rights write — custom, no rights, the fail-closed tag default, provenance in `derived_from`.
3. **Apps** — disabled; the deployments and call history stay.
4. **The record** — kept, marked `uninstalled`: the audit trail of what was installed, when, and by whom. A re-install of the same package name reuses the row — the disabled apps reactivate, the detached roles re-attach, and the record re-lands through an update (see the install service's reinstall path).

Data is not exported automatically — the admin exports the domains first; the admin UI's confirm dialog says so before the job enqueues. Two preflights refuse `409` at the plan step and the enqueue route, so neither reaches the job; the service runs both again inside `call`, and the job keeps the checks because state can change between enqueue and execution.

- **An open branched draft** on one of the package's domains — the same refusal `Domain::Drop` holds at execution time.
- **A dependent package** (`Uninstall.dependents_refusal`): another live `core.InstalledPackage` holds rights on a domain this package provides. The refusal names the blocking packages and the domains. The record keeps no manifest `requires` list, so the check reads the dependency the persisted data does carry — the rights the other package's role templates' permission lines and its apps' grant targets hold on the dropped domains. The archive validation allows a grant target only on a provided or a required domain, so rights there mean a requirement there.

---

## HTTP surface

The same install, upgrade, and uninstall move over the wire. Source files: [`src/package/routes.cr`](../../src/package/routes.cr), [`src/package/install_job.cr`](../../src/package/install_job.cr), [`src/package/upgrade_job.cr`](../../src/package/upgrade_job.cr), [`src/package/uninstall_job.cr`](../../src/package/uninstall_job.cr). The routes register before the REST catch-all, so the `/Api/core/Package/*` URLs answer the package concern, never the document concern's flat routes for a (non-existent) `core.Package` doctype. Every route answers `404` while `packages.registry_url` is empty — the concern exists only on an instance that configured a registry — before any authentication context, CSRF check, or RBAC gate reads the request, so a disabled installation leaks nothing and never falls through to the document pipeline.

| Method | Route | Description |
| --- | --- | --- |
| `GET` | `/Api/core/Package/catalog` | The verified registry index with the catalogue metadata (tags, license, repository, verified, site, content counts, per-version release dates and notes), marked with the installed version and status per package. Answers `404` while `packages.registry_url` is empty, like every route of the table. |
| `GET` | `/Api/core/Package/catalog/:name/readme` | The package's README, fetched from the registry server-side (the browser never talks to the registry). Answers `text/markdown`; `404` when the package is missing from the index or carries no readme; `502` on an upstream failure. |
| `POST` | `/Api/core/Package/plan` | Body: the package archive (zip, `signature` query parameter required) **or** a JSON `{name, version, into?, roles?}` object that resolves through the registry. Query (upload form): `into=provided=target,…`, `roles=name,…`. Synchronous dry run — answers the plan JSON, writes nothing. |
| `POST` | `/Api/core/Package/install` | Body: the archive or the same JSON object. Verifies synchronously — the static consistency, record, target-name, template-lineage, and role checks (a refusal the verify phase catches never enqueues; the job re-runs every gate at execution time) — stages the archive as an artifact, enqueues the `package_install` job, answers `202` `{"job_id", "package", "version", "status_url"}`. |
| `POST` | `/Api/core/Package/:name/upgrade` | Body: the new release's archive (`signature` query parameter required) **or** a JSON `{name, version}` object that resolves through the registry (the body's `name` must match the route's). `dry_run=true` answers the upgrade plan synchronously (the drift list, the template impact, the dropped doctypes). Otherwise pre-verifies — a drift refusal without `allow_partial=true` answers `409`, listing every drifted surface (kind, id, state), before any job row exists — and enqueues the `package_upgrade` job, answering `202`. An upgrade cannot rename: the installed domain map is fixed. |
| `POST` | `/Api/core/Package/:name/uninstall` | No body. Enqueues the `package_uninstall` job, answers `202` `{"job_id", "package", "status_url"}`. `404` when no live record carries the name; `409` when it is already uninstalled, when a draft branched from one of the package's domains is open, or when another live installed package holds rights on a domain this package provides. |
| `GET` | `/Api/core/Package/install/:job_id` | Job status, one route for the three package job kinds: `{"id", "status", "error", "result", "details"}`. |

There is no wait mode: the plan routes answer synchronously, the mutating routes always enqueue, and the caller polls the status route (the admin dialogs poll; the CLI is the synchronous operator path).

All routes authenticate through the normal JWT middleware. The POSTs require the `X-Requested-With` header (the CSRF rule, with the IAM API-key-bearer bypass). The status route is **requester-scoped**: the job payload carries the requesting `account_id`, and the route answers only when it matches the caller. An unknown job, a foreign account, and a foreign job kind all answer `404`, never `403`, so job ids do not leak. Preview mode answers `422` on every POST.

### Access control

Before every grant runs the **feature gate**: a non-empty `packages.registry_url`. A disabled concern answers `404` on every route — the first line of each handler — before the CSRF check, the RBAC gates, and the body read, so the surface does not exist for the caller in any shape. The gates below apply once the feature is on.

An install always creates its domains fresh, so the plan and install routes gate on **create** `core.Domain` and **create** `iam.RoleTemplate`. The gate runs before the request body is read, so a caller without the keys never teaches the route anything about an upload. A manifest that ships apps also demands **create** `app.App` — that gate runs after the archive read and before every existence check, so a caller without the key learns nothing about target names. A request that ticks suggested roles demands **create** `iam.Roles` beside it — the install writes them as system; the gate runs after the body read, and a caller without the key learns nothing about the package. A package whose ticked suggested roles include the `anonymous` name, or whose seed rows target `iam.Roles.anonymous`, needs a caller at level 100. Upgrade carries no roles payload. Every gate refusal names the missing key — `Forbidden — missing create on core.Domain` — the same `action on domain.Doctype` label the grant diagnostics use, so a builder or an agent can self-correct; the label names no target, so the early order stays.

The upgrade route first runs a pre-parse gate: a package always provides at least one domain, so a caller with neither **create** nor **update** `core.Domain` cannot run any upgrade and learns nothing about the upload. After the archive parses it gates per surface against the installed record and the uploaded release: every existing top-level surface (an installed domain, a live role template, or a live app the release updates) demands **update** `core.Domain`, `iam.RoleTemplate`, or `app.App`, and every top-level surface the release adds demands **create** on the same doctype. The same preflight checks the surfaces inside each domain bundle and its seed rows: existing doctype and document-view rows need **update**, new rows need **create**, removed views need **delete**, collection-view rows need **create** or **update**, new bundled and seed document rows need **create** on the target doctype, and bundled role templates need their **create** or **update** permission and pass `RBAC::RoleAuthority.authorize_transition`. An app-scoped caller's grant is a ceiling on every check: a surface the grant does not cover answers `403` even when the role holds the permission. A release that ships apps also refuses an app-scoped caller (`403`): the packaged app writes replace operator-only fields (`grants`, `active_deployment`) under the system actor (`App::FieldGuard`). The preflight runs before the plan and any job row write. The job repeats the same preflight with the rebuilt caller context, and `Upgrade.call` enforces it again beside the template role-authority ceilings. The catalog and its readme are reads: they hold **create** `core.Domain` alone — the same key the `/Configure/packages` page's section guard demands — so opening the page never walks into a `403` the browse surface alone raises. The uninstall gates are the strongest of the concern: **delete** on `core.Domain` (the teardown drops domains) and **delete** on `iam.RoleTemplate`, both class-level and checked before the package record is read; the conditional **update** `app.App` gate runs once the record names apps. Every job rebuilds the caller's authorization context at execution time (`ImportExport::CallerContext`) and re-runs the same gates — an authorization change between enqueue and execution applies. The rebuild revalidates the live account, role assignment, role, app grant, and API key through `IAM::LivePrincipal`; a revoked credential fails the job.

### Upload handling and enqueue-time validation

The request body is the archive; the options ride the query string. `into` entries are `provided=target` pairs (the CLI's grammar), and a target name must satisfy the live-domain grammar — lowercase alphanumeric + dashes, never a `_` prefix (the same rule the domain import route holds); `roles` is a comma-separated list of suggested-role names. On the registry JSON body the same options are strict when present: an `into` that is not an object (or carries a non-string value), and a `roles` that is not an array of strings, answer `422` — never a silent discard. An `into` or `roles` query parameter on the JSON path also answers `422`: the options ride the body there, and the route never discards them. Every archive upload carries the publisher's base64 signature in the `signature` query parameter — a missing or unverifiable signature answers `422` before the archive parses (`--allow-unsigned` exists on the CLI only). A body over `packages.max_bytes` answers `413` — the body is drained up to a hard ceiling before the answer, so the edge relays the status instead of reporting a `502`. A body that is not a zip answers `422`; an unreadable or inconsistent package answers `422` with the reader's message (`CHECKSUMS` verification included). The install and upgrade routes run the plan synchronously before enqueueing, so a refusal the verify phase catches never creates a job row: the static checks, the record state, the target and template names, the roles — and, on the uninstall route, the branched-draft and dependents gates. The job re-runs every gate at execution time; state and authorization can change between enqueue and execution, and those late refusals surface on the status route, not at the door.

Every spooled upload dies with the request: both `413` paths, the not-a-zip and unreadable-package refusals, and a mid-spool exception delete the temp file. The registry path deletes its downloaded archive when the file write or the signature check raises. The install and upgrade jobs delete the downloaded package in an `ensure`.

The plan response is the manifest identity (`{name, version, title, publisher}`), the domain pairs (`{provided, target}`), the doctypes, the role templates, the offered suggested roles (the caller ticks a subset), the apps (`{slug, rights}` — `rights` counts the app grants' actions), the seed row count, the manifest's `facet` range, this build's `facet_version`, and the required domains. The upgrade plan adds the version move (`installed_version`, `target_version`), the drift list (`{kind, id, state}`), the template impact preview, the removed doctypes, and the seed conflicts (rows the kept definitions refuse).

### The `package_install` job

`InstallJob < Jobs::Handler`, kind `package_install`, `max_attempts: 1` — a job runs once, the caller fixes the input and submits again — and the queue's long lease horizon (`jobs.long_lease_ttl_s`), the lease sweep being the crash detector. The payload carries `{package_artifact_id, package_name, package_version, into, roles, account_id, role_id?, app_id?, api_key_id?}` — coordinates and one artifact id, never package content; the identity fields let a refusal name the package even when the stored bytes never parsed. Each run: the stored bytes spool to a temp file, `Archive.read` parses the zip, the gates re-run, and `Install.call` applies the whole package in one transaction. The success result is the install counters (`{name, version, domains, role_templates_created, role_templates_updated, role_templates_unchanged, roles_created, apps_created, deployments_created, seed_documents_created, surfaces}`). An expected failure (unreadable package, denied gate, verify rejection) returns a `Failed` result whose stored result carries `{expected: true, details}`; the status route drops the `expected` marker and surfaces `details` as a top-level array beside `error`. A crash-class failure (vanished artifact, database error) raises `Jobs::JobError` — with one attempt it is terminal.

The upgrade and uninstall jobs follow the same shape — kind `package_upgrade` / `package_uninstall`, one attempt, the long lease, coordinates-only payloads (`{package_artifact_id, package_name, package_version, allow_partial, …}` and `{package_name, …}`), expected failures stored with the `expected` marker the status route strips. The upgrade's success result carries the merge counters plus `{domain_documents_updated, skipped_surfaces, surfaces, warnings, status}` (`installed` or `partially_upgraded`); the uninstall's carries `{domains_dropped, roles_detached, role_templates_deleted, apps_disabled, warnings}`.

### Completion events and notification

Every terminal outcome publishes one event on the `core` stream — `package_install_completed` / `package_install_failed`, `package_upgrade_completed` / `package_upgrade_failed`, `package_uninstall_completed` / `package_uninstall_failed` — with the job id as the document id, the requesting account as `actioner_id`, and an explicit empty fanout channel list (webhooks opt in by naming the event; a match-all binding never receives them). The notification to the requesting account points at the `core.InstalledPackage.{name}` record; on a failed install the record may not exist — the row keeps the dangling pointer, and the click simply does not resolve.

## Admin UI

`/Configure/packages` is a Configure section gated on create `core.Domain` beside the instance feature — the `packages.registry_url` the section table names as its feature. The `me` flag (`packages.enabled`) keeps the section out of the sidebar, the command palette, and the landing candidates when no registry is configured, and the section guard answers `404` on a typed URL; the backend routes refuse the same way. The **PackageBrowser** view has three tabs — **Browse** (the catalog cards), **Installed**, and **Updates** (the installed packages for which the catalog holds a newer release) — each with a count. The browse tab holds the search (substring match on name, title, summary, and publisher; a `#tag` token prefix-matches the tags; `/` focuses the field), the tag chips with their package counts, and a **verified only** toggle that renders when at least one entry is a reviewed package. Each card shows the monogram, the review pill, the publisher, the summary, the tag chips, the content-count line, the latest version and license, and the status pill (`Installed`, or `Update {version}` when the catalog holds a newer release); the whole card is one button that opens the detail page. A filter combination with no match renders an empty state with a **Clear filters** reset. A fetch that fails (the registry being configured but unreachable) hides the tabs and the search — the note explains the state, and the installed list stays, so Upgrade and Uninstall keep working.

A card opens **`/Configure/packages/[name]`** — the package detail page. It opens with the back link and the package header — the monogram, the review pill (`Verified`, or `Community` for `verified: false`), the byline with the latest release date, the summary, and the tag chips (each browses that tag); no page header sits above it. The README renders through the app's allowlisted markdown renderer, fetched through the catalog readme route; an index entry without a `readme_url` hides the article and the aside spans the row, its cards flowing as a grid. The **Version** card lists the releases with their date and notes; the latest release is preselected, the action installs (fresh) or updates (newer release), selecting the installed release disables the action, and selecting an older one shows the forward-only note. For accounts with create `iam.RoleTemplate`, the **Capabilities** and **Requirements** cards render a real `planRegistryPackage` dry run: the domains (each with its doctype count), the templates, the apps (each with the count of required rights its grants carry), and the seed rows; and — because a rendered requirements card means the dry run passed — every requirement row reads as met: the manifest's `facet` range with the build's own version (the plan response echoes `FACET_VERSION`), and each required domain as present. Other accounts install without them. The aside completes with License (a plain-English note per SPDX id, and a link to spdx.org for the known ids), Repository, and Vendor cards. A package missing from the catalog renders an in-page not-found state.

The install and update actions open `InstallPackageDialog` / `UpgradePackageDialog` with the registry source — the dialog plans as soon as it opens, and the browser never touches an archive. The page header's **Upload** button keeps the archive path for private packages. The installed and updates tabs render the `core.InstalledPackage` records (name, version, publisher, status, the domain count, the update target) with the per-row affordances: **Upgrade** (opens `UpgradePackageDialog`) and **Uninstall** (opens `UninstallPackageDialog`). The tabs carry live installs only — an `uninstalled` record takes no marketplace tab (the Installed count included), and the record survives server-side for the audit trail and the reinstall path: the browse card or the detail page installs the package again.

`InstallPackageDialog` covers both install sources: a package pick (`.facet-pkg` / `.zip` plus the publisher's optional `.sig` file — the browser reads the file and passes its base64 content as the `signature` parameter), or a registry source (`{name, version}` — the dialog opens straight into the plan). Both land on the plan review (an editable target name per domain, the ticked suggested roles — each change re-runs the plan after a debounce), then the outcome driven by the status poll — the counters report on success, the backend's refusal message and structured details on an expected failure. A poll that outlives its 120 s window closes the dialog while the job keeps running; the notification reports the outcome.

`UpgradePackageDialog` covers both sources — the new release's archive upload, or the registry release picked in the catalog — and shows the dry-run plan: the version move, the drift list with its `modified` / `deleted` states, the template impact preview (per affected role: members, lines added and removed, the widening badge), the dropped doctypes, the seed conflicts — and demands the explicit partial-upgrade confirmation when the plan lists drift (`allow_partial=true`). The report renders the landed status, the skipped surfaces, and the warnings.

`UninstallPackageDialog` renders what the teardown removes from the record's own content (the domain map's targets, the template and app surface names), points at the domain export for the data the uninstall drops, and demands an explicit export confirmation before the job enqueues. The report renders the teardown counters and the warnings.

The HTTP calls live in `frontend/src/lib/packages/packagesClient.ts` (`fetchCatalog`, `fetchReadme`, `planPackage`, `planRegistryPackage`, `enqueuePackageInstall`, `enqueueRegistryInstall`, `planPackageUpgrade`, `planRegistryUpgrade`, `enqueuePackageUpgrade`, `enqueueRegistryUpgrade`, `enqueuePackageUninstall`, `fetchPackageJobStatus`, `pollPackageJob`, plus the report normalisers and the semver helpers), all behind an injectable fetch and covered by the Vitest `server` specs. The installed rows load through `frontend/src/lib/packages/installed.ts` over the data driver. The browser, the detail view, and the dialogs carry Storybook play functions.

---

## Relationship to other concerns

- `doc/backend/portable-domains.md` — the per-domain payload format and the import service a package install drives. `Portable::Import` carries the `PackageIdentity` parameter that stamps role-template lineage (`source: {package, version}`), and `Package::Install` reuses its document import and gates for the seed pass.
- `doc/backend/app-system.md` — `app.App` / `app.Deployment`, the surface a packaged app installs into.
- `doc/backend/rbac.md` — role templates and composition, the surface `roles/` and `role_templates/` install into.
- `doc/plans/marketplace-v1.md` — the full plan: phases, risks, and the open decisions with their recommendations.
