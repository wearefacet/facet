# Packages

**Files:** `src/package.cr` (require root), `src/package/` (`constraint.cr`, `manifest.cr`, `checksums.cr`, `archive.cr`, `rewrite.cr`, `install.cr`, `cli.cr`), `src/domain/portable/rewrite.cr`, `src/cli/commands.cr`, `src/main.cr`, `data/seeds/core.InstalledPackage/definition.yml`

A **package** is a versioned unit an administrator installs into a Facet instance in one action. It is an **envelope around unchanged domain bundles**: `domains/` carries `format_version: 2` portable-domain bundles exactly as `facet domain:export` produced them (see [`portable-domains.md`](portable-domains.md)), and the envelope adds what a bundle deliberately lacks — a manifest, role templates, suggested roles, hosted apps, seed reference data, and a checksum sheet.

The plan (`doc/plans/marketplace-v1.md`) stages the full marketplace concern. What exists today is **P0 + P1**: the package format (the manifest schema, the version-range grammar, the `CHECKSUMS` integrity sheet, the archive reader/writer, the cross-reference validation, the `facet package:build` CLI) and the install service (`Facet::Package::Install` — the atomic multi-domain install with rename rewriting, role templates, suggested roles, apps, seed data, and the `core.InstalledPackage` record, driven by `facet package:install`). The HTTP install surface, the upgrade / uninstall services, and the signed registry do not exist yet.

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

One line per file, `<sha256-hex>` + two spaces + the package-relative path, sorted — coreutils `sha256sum` text format, so an operator can cross-check a package by hand. `CHECKSUMS` never lists itself. `Checksums.verify` collects every problem (missing file, extra file, mismatch) before raising, and `Package::Archive.read` runs it before parsing anything when the tree claims to be a built package.

## Reading and validating (`Package::Archive`)

`Archive.read(path)` accepts a directory or a zip (`.facet-pkg`/`.zip` extension or `PK` magic bytes). The zip path extracts to a temp directory first, refusing unsafe entry names (`..`, absolute paths) and duplicate names after normalisation, and finds the package root one level deep at most. Reading is strict about layout: a stray file under `domains/`, an app without `app.yml`, a YAML entry that does not parse — each names the offending path. Domain bundles inside `domains/*.facet-domain/` are read by the portable reader itself, and its `Archive::Error` is re-wrapped as `Package::Error` so the package surface raises one error type.

`Archive.validate(envelope)` cross-references the sections against the manifest and returns a problem list (empty means consistent):

- `domains/` carries exactly the `provides.domains` set, and each bundle's own `source_domain` matches its slot name (the slot is the default target name at install).
- `role_templates/` and `apps/` match their provides lists exactly.
- Suggested roles carry `label` (string), `level` (integer), and `template_refs` that only reference provided templates.
- Every packaged app ships a non-empty `dist/`.
- Seed rows only land in provided domains (`seed/{Domain.Doctype}/…`), and only in doctypes the package's own bundle declares — a row for an undeclared doctype would land raw, under a definition no one describes.

`Archive.read` does structural reading; `validate` judges consistency. The build runs both; `Package::Install` runs the same pair before writing anything.

## Build CLI

```sh
facet package:build <dir> [--output PATH]
```

Validates the manifest, reads every section, runs the cross-reference checks (aborting with the full problem list), stages the clean tree, writes `CHECKSUMS` into the stage, and zips it to `--output` (default `./{name}-{version}.facet-pkg`). The command never writes into the source directory. The plan's test-instance gate (the build also runs the full install plan against an empty test database) joins when the plan service exists (phase P2).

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

`Install.call(db, envelope, into:, roles:, actor_id:)` installs a package in **one outer transaction**. Every rejection happens before any write (the verify phase) or inside the transaction — a failed install leaves the instance untouched. A phase answers a refusal with a `Facet::ServiceError`; the transaction block returns it and `with_transaction` rolls back.

`Install.plan(db, envelope, into:, roles:)` runs the same checks without writing and returns the plan the CLI prints: the domain pairs (`provided → target`), the template, role, and app names, and the seed row count.

The verify phase:

- runs `Archive.validate` — an inconsistent package is refused with its first problem;
- checks the manifest's `facet` range against this build (`Constraint.satisfied?`);
- checks every `requires.domains` name exists on the instance;
- resolves the target names — every provided domain must land under a name no live domain holds (a fresh install never merges), so a collision is a `409` that names the `--into` escape;
- checks the ticked roles exist in the package and are composed — a descriptor with an empty `template_refs` would land as a permissionless custom role.

The install order, and what each phase does:

1. **Domains** — each unchanged bundle goes through `Portable::Import` under its target name, stamped with the package identity (`PackageIdentity`) so role templates carry `source: {package, version}` lineage.
2. **Role templates** — rewritten per the map, stamped with the package lineage, and gated: a name held by a hand-authored template or another package is a refusal. Re-installing the same content counts as `unchanged`.
3. **Suggested roles** — the `--roles` ticked subset, created as composed `iam.Roles` documents (the composition derives the rights from the templates).
4. **Apps** — each app is registered `active` with the author's fields (a whitelist — instance fields such as `host` are the operator's), grants rewritten per the map; `dist/` uploads into one `app.Deployment`, created at the next revision and activated — the same two-step the deploy route runs.
5. **Seed data** — through the same structural, unique, and secret gates a bundle row takes (the F7 seed refusal stays on the plain domain import route; the package install path is the one place seeds are allowed), rewritten per the map in one pass.
6. **The record** — one `core.InstalledPackage` document (`core.InstalledPackage.{name}`) with one surfaces entry per installed doctype, document view, collection view, role template, and app.

The installer writes under the actioner id `system:package` (seed rows keep `system:import`), distinguishable in the audit log from `system:import` and `system:publish`.

### Surfaces and fingerprints

Each surfaces entry is `{kind, id, fingerprint}`, fingerprinted from the stored projections — the exact rows an upgrade re-reads. The fingerprint is the first 12 hex chars of the SHA-256 of the surface's canonical JSON — the same convention the role-template version stamp uses. Role templates fingerprint their content without the `source` stamp (the stamp carries the version, not the governed rights); apps fingerprint their grant set (the part the package owns — instance fields such as `host` change legitimately). The upgrade service (phase P4) recomputes the hashes to detect hand edits.

### The `core.InstalledPackage` record

A seeded doctype in the `core` domain (one document per installed package):

| Field | Notes |
|---|---|
| `name` | the manifest name — the stable identity across versions; unique |
| `package_version` | the installed release's strict semver; the plan's `version` field name is taken — `version` is a reserved `projections` column |
| `publisher` | the manifest publisher, optional |
| `installed_at`, `installed_by` | when, and who (`system` for a CLI install) |
| `upgraded_at` | absent until the first upgrade |
| `domain_map` | `{crm: "crm2"}` — provided name → target name |
| `surfaces` | list of `{kind, id, fingerprint}` |
| `status` | `installed`, `partially_upgraded`, `uninstalled` |

## Install CLI

```sh
facet package:install <path> [--into provided=target,...] [--roles name,...]
```

`<path>` is a `.facet-pkg` zip or its unpacked directory; `CHECKSUMS` is verified before anything parses. The command prints the plan screen (what will land and under which names), then installs, then prints one summary screen (created / merged domains, template counts, roles, apps and deployments, seed rows, surface count).

A CLI run has no event subscribers, so the event manager is an `InProcessManager` — the post-commit flush drops the enqueued events instead of requiring Redis. Index DDL runs synchronously inside the install transaction, and the background index fibers drain before the pool closes.

The CLI is the only install surface in P1. The HTTP routes (plan route, install job, admin dialog) join in phase P2.

---

## Relationship to other concerns

- `doc/backend/portable-domains.md` — the per-domain payload format and the import service a package install drives. `Portable::Import` carries the `PackageIdentity` parameter that stamps role-template lineage (`source: {package, version}`), and `Package::Install` reuses its document import and gates for the seed pass.
- `doc/backend/app-system.md` — `app.App` / `app.Deployment`, the surface a packaged app installs into.
- `doc/backend/rbac.md` — role templates and composition, the surface `roles/` and `role_templates/` install into.
- `doc/plans/marketplace-v1.md` — the full plan: phases, risks, and the open decisions with their recommendations.
