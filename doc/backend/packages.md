# Packages

**Files:** `src/package.cr` (require root), `src/package/` (`constraint.cr`, `manifest.cr`, `checksums.cr`, `archive.cr`, `cli.cr`), `src/cli/commands.cr`, `src/main.cr`

A **package** is a versioned unit an administrator installs into a Facet instance in one action. It is an **envelope around unchanged domain bundles**: `domains/` carries `format_version: 2` portable-domain bundles exactly as `facet domain:export` produced them (see [`portable-domains.md`](portable-domains.md)), and the envelope adds what a bundle deliberately lacks — a manifest, role templates, suggested roles, hosted apps, seed reference data, and a checksum sheet.

The plan (`doc/plans/marketplace-v1.md`) stages the full marketplace concern. What exists today is **phase P0**: the package format — the manifest schema, the version-range grammar, the `CHECKSUMS` integrity sheet, the archive reader/writer, the cross-reference validation, and the `facet package:build` CLI. The install / upgrade / uninstall services, the signed registry, and the HTTP + admin surfaces do not exist yet.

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
- Seed rows only land in provided domains (`seed/{Domain.Doctype}/…`).

`Archive.read` does structural reading; `validate` judges consistency. The build runs both; the future install service runs the same pair before writing anything.

## Build CLI

```sh
facet package:build <dir> [--output PATH]
```

Validates the manifest, reads every section, runs the cross-reference checks (aborting with the full problem list), stages the clean tree, writes `CHECKSUMS` into the stage, and zips it to `--output` (default `./{name}-{version}.facet-pkg`). The command never writes into the source directory. The plan's test-instance gate (the build also runs the full install plan against an empty test database) joins when the plan service exists (phase P2).

---

## Relationship to other concerns

- `doc/backend/portable-domains.md` — the per-domain payload format and the import service a package install will drive. `Portable::Import` already carries a `PackageIdentity` parameter that stamps role-template lineage (`source: {package, version}`).
- `doc/backend/app-system.md` — `app.App` / `app.Deployment`, the surface a packaged app installs into.
- `doc/backend/rbac.md` — role templates and composition, the surface `roles/` and `role_templates/` install into.
- `doc/plans/marketplace-v1.md` — the full plan: phases, risks, and the open decisions with their recommendations.
