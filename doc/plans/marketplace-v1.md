# Plan — Marketplace v1 (installable packages)

Status: **shipped — v1 landed in `0.2.7` (P0–P5).** The package format, the install, upgrade, and uninstall services, the registry, the signatures, and the admin UI are in the tree; see [`../backend/packages.md`](../backend/packages.md). The P6 content work (the first catalog packages and the public catalog page on facetapp.tech) lives outside this repository — the CI signing step lives in the registry's own repository.
Verified against the tree on 2026-12-08 (`0.2.7` branch, `b3ed86c`).
Extends [`../backend/portable-domains.md`](../backend/portable-domains.md),
[`../backend/rbac.md`](../backend/rbac.md) → Role templates and
composition, [`../backend/app-system.md`](../backend/app-system.md), and
[`../backend/draft-domains.md`](../backend/draft-domains.md).

---

## 1. Summary

A **package** is a versioned, signed unit that an administrator installs
into a Facet instance in one action. A package holds:

- one or more domain definitions (doctypes, views, hooks, Lua scripts),
- role templates,
- optional hosted apps (registration + static build),
- optional reference data (for example pipeline stages).

Marketplace v1 is **not a store**. It is four things:

1. A package format (an envelope around the existing portable-domain
   bundle).
2. An install / upgrade / uninstall service on the instance.
3. A static, signed registry index that Amplitude curates.
4. A catalog page in the admin UI (and on the public site), generated
   from the same index.

v1 has no payments, no third-party publishers, and no ratings. All
packages are first-party and free. Revenue stays on services (design,
hosting, customization), which matches the service-first model.

**Verdict: feasible, with low to medium risk.** The portable-domain bundle,
the import service, the version gate, the grant tickets, and role
templates (with a `source: {package, version}` field that is already
reserved for this use) give about 60–70 % of the mechanism. The gaps are
the package envelope, multi-domain atomic install, rename rewriting
outside domain bundles, app packaging, provenance and drift tracking,
and a relaxed version gate for upgrades that skip releases.

---

## 2. Current state (what 0.2.7 already gives)

| Capability | State | Where | Use for packages |
|---|---|---|---|
| Domain bundle format v2 (dir / zip / tar.gz, YAML entries, Lua sidecars via `!read_file`) | Shipped | `src/domain/portable/archive/` | **Reused as is** as the per-domain payload |
| Fresh import, atomic in one transaction | Shipped | `Portable::Import.call` | Fresh install of a domain |
| Merge import with the version gate (`schema_version` +1, migrations, `$force`) | Shipped | `Import#upsert_doctype_merge` | Upgrade path |
| Authoring gate on bundled definitions (schema, script, draft target, named scopes) | Shipped (B-302) | `Import` | Install-time validation, free |
| Replication invariant gate, composition graph check | Shipped | `Import` | Cross-domain packages stay consistent |
| Grant tickets for cross-domain edges, filed **inactive** by a system actor | Shipped | `Grants::PublishTickets` | Package domains that read other domains ask for consent, they never take it |
| `--into` rename with id, reference, view-template relink | Shipped | `import/rewrite.cr`, `PublishGate.domained_content` | Namespace collision handling |
| Reference data (`documents/`) with structural, unique, and secret gates | Shipped (CLI only) | `Import#reconcile_documents` | Seed data. HTTP import refuses `documents/` today (§4.6) |
| HTTP import as a background job, notification on completion | Shipped | `import_job.cr`, `routes.cr` | Install runs as a job |
| Role templates, composition, propagation, impact preview, `dangling_template_path` check | Shipped in 0.2.7 | `src/rbac/role_composition.cr`, `iam.RoleTemplate` | Package rights. `source` already exists on the template definition |
| App registration + grants (required / optional) + deploy of a static build + rollback | Shipped | `app.App`, `app.Deployment`, `src/app/deploy.cr` | Package apps |
| App discovery (grant ∩ role cross-section) | Shipped | `GET /Api/iam/apps/:slug/discovery` | Lets a packaged app adapt to the installing role |
| Lazy read-time migration of documents along the migration chain | Shipped | `Document::Migrate` | Upgrades do not rewrite data eagerly |
| Multi-gap migration validation (`validate_migrations` walks `current...target`) | Shipped | `src/doctype/validation.cr:779` | Upgrades across several releases (§4.4) |
| Sandboxed Lua (no `os`, `io`, `package`; memory + instruction budget) | Shipped | `src/lua/engine.cr` | Limits the blast radius of package scripts |
| Dev watcher on a folder of bundles | Shipped | `src/dev/domain_watcher.cr` | Package authoring loop |
| Fixture bundles (`crm`, `hr`, `ops`, `production`, `identity`) | Shipped | `data/fixtures/` | First candidates for catalog packages |

---

## 3. The current portable format — review

The domain bundle is a good base. It is deterministic, reviewable in a
diff, and it carries everything a domain **definition** needs. For a
package it has these limits:

| # | Limit | Effect on packages |
|---|---|---|
| F1 | One bundle = one domain. `bundle.yml` has no name, no package version, no dependency list, no minimum Facet version (`facet_version` is the **producer** version, informational only). | Needs an envelope with a manifest. |
| F2 | Multi-domain CLI import is **not atomic**: the batch stops on the first failure and keeps the earlier domains. | A package install must be all or nothing. `Import.call` already uses `with_transaction(ignore_if_set: true)`, so an outer transaction can wrap several domains (§4.2). |
| F3 | The bundle carries no role templates, no roles, no apps, no deployments, no `core.DomainGrant` rows. | The envelope carries them as separate sections. |
| F4 | The merge branch does not update the `core.Domain` document (hooks, `context_sets`, description stay as they are on the target). | An upgrade that changes domain hooks or context sets is lost silently. Needs a package-mode domain-document reconcile. |
| F5 | The merge branch never deletes doctypes or general collection views. | Acceptable for v1 (safe default). An upgrade can only add or change doctypes. Record removed doctypes as a warning. |
| F6 | The version gate requires `schema_version == live + 1`. | An instance that skips a package release (v1 → v3) cannot upgrade in one step, even when the chain of migrations is complete (§4.4). |
| F7 | The HTTP import refuses a bundle with `documents/`. | Reference data cannot install through the UI. The refusal protects **export** (read on `core.Domain` must not widen to row reads). Import of signed package seed data does not have that risk (§4.6). |
| F8 | `--into` rewrites domain-bundle content only. | Role template lines (`on: crm.Deal`), app grants (`target: crm.Contact`), and app discovery assumptions must follow the rename too (§4.3). |
| F9 | No integrity data: no checksum, no signature. | Required before an instance fetches a package from a URL. |
| F10 | Seed documents are idempotent on create only ("document updates on merge are out of scope"). | Fine for v1: reference data installs once and then belongs to the customer. |

**Decision for the format:** keep `format_version: 2` domain bundles
unchanged inside the package. Do not add package fields to `bundle.yml`.
The reader ignores unknown keys today, but a separate manifest keeps the
two concerns apart, and the dev watcher and fixtures keep working.

---

## 4. Design

### 4.1 Package layout (`.facet-pkg`, a zip)

```
crm-b2b-1.2.0.facet-pkg/
├── package.yml                       # manifest (below)
├── domains/
│   └── crm.facet-domain/             # unchanged v2 domain bundle
├── role_templates/
│   ├── crm_sales.yml                 # { content, meta } — iam.RoleTemplate
│   └── crm_manager.yml
├── roles/                            # optional suggested roles (composed only)
│   └── sales.yml                     # { name, label, level, template_refs }
├── apps/
│   └── pipeline-board/
│       ├── app.yml                   # app.App content minus instance fields
│       └── dist/…                    # static build
├── seed/                             # reference data, same entry shape as documents/
│   └── crm.PipelineStage/…
├── README.md                         # shown in the catalog
└── CHECKSUMS                         # sha256 of every file
```

`package.yml`:

```yaml
format: 1
name: crm-b2b                    # ^[a-z][a-z0-9-]*$, globally unique in the registry
version: 1.2.0                   # semver
title: CRM for B2B
summary: Companies, contacts, deals, pipeline.
publisher: amplitude
license: Apache-2.0              # per package; decided per package (§8, D7)
facet: ">=0.3.0 <0.5.0"          # compatible Facet range, checked before anything else
provides:
  domains: [crm]                 # default target names, renamable at install
  role_templates: [crm_sales, crm_manager]
  apps: [pipeline-board]
requires:
  domains: [iam]                 # domains that must exist (by name, after rename)
  packages: []                   # package dependencies — v1: empty only (§8, D5)
migrates_from: ">=1.0.0"         # oldest installed version this release upgrades in one step
```

The instance-specific app fields (`host`, `client_id`, `owner_id`,
`service_*`, `active_deployment`) never appear in `app.yml`. The
installer writes them.

### 4.2 Install service (`Facet::Package::Install`)

One job (`package_install`), one outer transaction:

1. **Read and verify** — check the signature of the archive (§4.5),
   `CHECKSUMS`, `facet` range, `requires`. Reject before any write.
2. **Plan** — resolve target names (default, or the admin's renames),
   detect collisions, compute the rights each app asks for and the
   cross-domain edges. The `plan` is returned by a dry-run route and
   shown to the admin **before** the install. This is the review step:
   no draft domain is needed, because the plan screen shows the same
   information and the import already runs every authoring gate.
3. **Domains** — `Portable::Import.call(txn, bundle, into: target)` per
   domain, inside the one outer transaction. Grant tickets file inactive
   (system actor), or active when the installer holds `activate` on
   `core.DomainGrant` (same D11 rule as publish).
4. **Role templates** — create each `iam.RoleTemplate` with
   `source: {package, version}` after the rename rewrite (§4.3).
5. **Suggested roles** — create only when the admin ticks them; always
   composed (`template_refs`), never custom. Level is capped at the
   installer's level (normal `RoleAuthority`).
6. **Apps** — create `app.App` (status `active`, grants rewritten) and
   one `app.Deployment` from `dist/`, activated. `host` is set from the
   instance's app-host pattern when one is configured (§8, D6), or left
   empty for the admin to set.
7. **Seed** — `Import.import_documents` for `seed/`.
8. **Record** — write one `core.InstalledPackage` document (§4.6).
9. **Commit**, then post-commit event flush and index sync as today.

Any failure rolls the whole install back. The index DDL caveat from
publish applies (background `CREATE INDEX CONCURRENTLY` is not rolled
back); it is the existing, accepted trade-off.

### 4.3 Rename rewriting outside domain bundles

Extract the domain-segment rewrite (`import/rewrite.cr`) into a shared
`Package::Rewrite` with one entry point per surface:

| Surface | Fields rewritten |
|---|---|
| Domain bundle | existing behaviour |
| Role template | `permissions[].on`, `permissions[].except[]`, `visible_tags` keys |
| App | `grants[].target`, `assistant_prompt` is **not** rewritten (free text) |
| Seed documents | existing document rewrite |

The rewrite is by domain segment, never by string prefix, as today.

### 4.4 Upgrade service (`Facet::Package::Upgrade`)

Same job shape as install. Per surface:

| Surface | Rule |
|---|---|
| Doctypes | Merge branch with the version gate. **Change:** in package mode, accept `schema_version > live + 1` when `validate_migrations(definition, live)` finds every gap (the function already walks the whole range). The lazy migration then walks the full chain on read. The editor and publish doors keep the strict +1 rule. |
| `core.Domain` document | New package-mode reconcile: update hooks and `context_sets` from the bundle (F4). |
| Doctypes removed in the new release | Not deleted. Reported as a warning in the plan and the result. |
| Document / collection views | Existing merge reconciliation. |
| Role templates | Update in place → normal propagation to composed roles. The impact preview runs in the plan step, so the admin sees `+N rights, widens role X` before confirming. |
| Apps | New `app.Deployment`, activated. Grants updated. If new **required** grants make the app unusable for a role, the plan says so. Rollback = activate the previous deployment (exists today). |
| Seed | Create missing rows only (current idempotent rule). |

**Drift and the managed / custom rule.** At install and after each
upgrade, store a fingerprint per surface in `core.InstalledPackage`:
the canonical-JSON hash (`import/canonical_json.cr` exists) of each
doctype definition, view, role template, and app grant set as installed.
Before an upgrade, recompute the hashes:

- hash unchanged → **managed**: apply the upgrade.
- hash changed → **customized**: the plan lists it. v1 behaviour:
  refuse the upgrade of that surface (the rest of the package can still
  upgrade only when the admin confirms a partial upgrade — §8, D3). The
  diff is shown; merging it is a service.

Drift is computed on demand, not tracked by a flag that each write door
must flip. This avoids touching every write path, and it is always
correct, even for writes from the assistant, MCP, or SQL.

This mirrors the role template rule (edit → custom) without its cost:
an admin can edit freely; the system finds out at upgrade time.

### 4.5 Registry and trust

- **Index:** a static `index.json` generated from a git repo
  (`wearefacet/packages`), served from a CDN. Each entry: name, versions,
  `facet` range, sha256, download URL, title, summary, README URL.
- **Signature:** the index and each `.facet-pkg` are signed with an
  Ed25519 key (minisign-style detached `.sig`). The public key ships in
  the Facet binary; config may add keys (`packages.trusted_keys`) for an
  organization's private registry.
- **Fetch:** the instance fetches the index on demand from the admin UI
  (`packages.registry_url`, default the Amplitude CDN; empty disables
  remote fetch).
- **Offline:** upload of a `.facet-pkg` file through the admin UI or
  `facet package:install <file>`. The signature check still applies;
  `--allow-unsigned` exists on the CLI only (dev and private packages).
- **Licence alignment:** the BSL Additional Use Grant reserves the
  Facet marketplace for Amplitude. The registry URL is configurable for
  private, internal registries; a public third-party Facet marketplace
  stays a licence question, not a technical one.

### 4.6 New data and routes

`core.InstalledPackage` (seeded doctype, `core` domain):

| Field | Notes |
|---|---|
| `name`, `version`, `publisher` | from the manifest |
| `installed_at`, `installed_by`, `upgraded_at` | audit |
| `domain_map` | `{crm: "crm2"}` — default name → target name |
| `surfaces` | list of `{kind, id, fingerprint}` |
| `status` | `installed`, `partially_upgraded`, `uninstalled` |

Routes (all gated by `write core.Domain` **and** `write iam.RoleTemplate`;
an app surface also needs `create app.App`):

| Method | Route | Purpose |
|---|---|---|
| `GET` | `/Api/core/Package/catalog` | Proxied, verified registry index, marked with installed versions |
| `POST` | `/Api/core/Package/plan` | Dry run: archive (upload) or `{name, version}` + renames → plan |
| `POST` | `/Api/core/Package/install` | Enqueue `package_install` |
| `POST` | `/Api/core/Package/:name/upgrade` | Enqueue `package_upgrade` |
| `POST` | `/Api/core/Package/:name/uninstall` | Enqueue `package_uninstall` |

**Seed data over HTTP (F7):** allow a `seed/` section in the package
install path only. The F7 refusal stays on the plain domain import
route. Seed rows run through the same structural, unique, and secret
gates.

**Uninstall** reuses `Domain::Drop` per installed domain (refuses when a
draft is open, as today), deletes the package's role templates through
the existing `409 template_in_use` flow ("detach and delete" by default),
and disables the apps. Data is not exported automatically; the plan
step offers an export first.

### 4.7 Admin UI

- `/Configure/packages` — catalog (cards from the index), installed
  list with version, drift badge (`modified`), and available upgrade.
- Install dialog = the plan: target names (editable), doctypes, rights
  per app (required / optional), cross-domain grant tickets, suggested
  roles (tick boxes), seed row counts.
- Upgrade dialog = the plan with the template impact preview and the
  drift list.
- The role template picker already plans a **From packages** group by
  `source` (role-templates plan §8.3) — no change.

### 4.8 Authoring loop

1. Build the domain in dev mode (watcher) or in the app (draft →
   publish).
2. `facet package:build <dir>` assembles the envelope from a
   `package.yml` and the exported domain bundles, templates, and the app
   `dist/`, writes `CHECKSUMS`, and runs the full plan against an empty
   test instance (the existing test database) as a gate.
3. CI in `wearefacet/packages` signs the archive and regenerates
   `index.json` on merge.

The Odoo-study agent produces the domain bundles; the rest is assembly.

---

## 5. Phases

| Phase | Content | Size | Depends on |
|---|---|---|---|
| **P0** | Package manifest + reader/writer (`Package::Archive`), `package:build`, `CHECKSUMS` | S | — |
| **P1** | `Package::Install` — multi-domain atomic import, template + app + seed install, `core.InstalledPackage`, rename rewrite for templates and apps; CLI `package:install` | M | P0 |
| **P2** | Plan / dry-run route + install job + admin install dialog (upload only) | M | P1 |
| **P3** | Signature verification, registry index fetch, catalog page | S–M | P2 |
| **P4** | `Package::Upgrade` — fingerprints, drift, relaxed multi-gap gate (package mode), domain-document reconcile, template impact in plan | M–L | P1 |
| **P5** | Uninstall | S | P1 |
| **P6** | First 3–5 catalog packages (`crm-b2b`, `hr-core`, `assets`, `helpdesk`, …), public catalog page on facetapp.tech | M (content) | P3 |

P0–P3 give "install from a catalog"; that is the first release that is
useful to customers. P4 is the recurring-value feature ("we keep your
HR module current"). Rough order of magnitude at the current pace: P0–P3
in 2–3 weeks, P4 in 1–2 weeks, P6 runs in parallel as content work.

---

## 6. Risks

| Risk | Level | Mitigation |
|---|---|---|
| Upgrade of a customized domain corrupts data | Medium | Drift refuses the surface; lazy migration only; no deletes in v1 |
| Package Lua runs with system reach in hooks | Low (first-party) → High (third-party) | v1 first-party and signed. Lua sandbox already limits OS reach. Third-party needs review + capability declarations later |
| Name collisions (`crm` already exists) | Low | Plan step proposes a rename; rewrite covers every surface (§4.3) |
| App host / DNS on self-hosted instances | Medium | App installs with no host; admin sets it. Managed hosting derives it from a wildcard pattern |
| Index DDL not rolled back on a failed install | Low | Existing accepted trade-off; `Index::Manager` retry from platform shipped in 0.2.7 |
| Large packages over the upload cap | Low | Package install uses its own size cap (`packages.max_bytes`), not `artifact.max_upload_bytes` |
| Cross-package dependencies (CRM ↔ Sales ↔ Invoicing) | Medium | v1: `requires.domains` by name only, no package dependency graph |

---

## 7. Out of scope for v1

Payments and paid packages; third-party publishers and review; ratings;
package dependency resolution; automatic data merge on customized
domains; doctype deletion on upgrade; a SaaS one-click "buy and
provision" flow (it comes with the automated hosting track).

---

## 8. Open decisions

| # | Decision | Recommendation |
|---|---|---|
| D1 | Install directly to live, or through a draft domain? | **Live, with the plan screen as the review.** The import runs every authoring gate; a draft adds a step and loses replication (drafts are cut from replication). |
| D2 | Drift: computed on demand (hash) or a `managed` flag flipped by write doors? | **On demand.** No write-path changes; correct for every channel. |
| D3 | Upgrade with some customized surfaces: refuse the whole package, or allow a partial upgrade? | **Allow partial, with explicit confirmation**, status `partially_upgraded`. |
| D4 | Relax the +1 version gate for package upgrades only? | **Yes**, package mode only, gated by a complete migration chain. |
| D5 | Package dependencies in v1? | **No.** `requires.domains` by name only. |
| D6 | App host for packaged apps | Add an optional `apps.host_pattern` config (e.g. `{slug}.{instance}.facetapp.tech`) for managed hosting; self-hosted admins set the host. |
| D7 | Licence of catalog packages | Apache-2.0 for domain templates (they are a sales asset, not the moat), unless a package carries client-specific work. |
| D8 | Package scope name: `core.InstalledPackage` in `core`, or a new `pkg` domain? | **`core`.** Same place as other platform metadata; no new system domain to protect in `Domain::Drop`. |
