---
title: Install packages
description: Install a vendor's .facet-pkg from the marketplace or the CLI, upgrade it when a new release lands, and uninstall it with the data warning in mind.
type: how-to
audience: [admin, operator]
features: [PKG-01, PKG-02, PKG-03, PKG-04, PKG-05, PKG-06, PKG-07, PKG-08, PKG-09]
verified_at: db625a00
sidebar:
  order: 2
---

A vendor offers Brightwater a CRM: two domains, their doctypes and views, a
set of role templates, a dashboard app, and some starter data. It ships as
one `.facet-pkg` file. Ravi opens the marketplace, reads the package page,
reviews the plan, confirms — and the CRM lands complete, in one transaction,
under the domain names he chooses.

A **package** bundles whole domains, role templates, apps, and seed data into
one signed archive. The **marketplace** at **Configure → Packages →
Marketplace** browses a vendor's catalog and installs from it. The CLI does
the same work from a terminal, and is the operator path. Every install is
one transaction: a refused package leaves the instance untouched.

## When to use this

- A vendor ships a domain family as a package and you prefer install over
  hand-building.
- An installed package published a new release, and you must apply it.
- A package no longer serves you, and you must remove it cleanly.

## Before you start

- **The gates.** Installing needs create on `core.Domain` and create on
  `iam.RoleTemplate`; a package that ships apps also needs create on
  `app.App`. Uninstalling needs delete on both `core.Domain` and
  `iam.RoleTemplate`. Every refusal names the missing key.
- **Trust.** The instance verifies each archive's detached Ed25519
  signature. It trusts the key built into the release, plus any PEM keys the
  operator lists under `packages.trusted_keys` in the config. The CLI
  accepts `--allow-unsigned` for dev packages; the web UI never skips the
  check.
- **The registry.** The whole surface needs `packages.registry_url` in the
  config. Without it the Packages section does not exist: the entry stays
  out of Configure, a typed URL answers `404`, and the API routes refuse
  the same way. Set the URL to turn the marketplace on.

## Steps

### 1. Find the package

Open **Configure → Packages → Marketplace**. The **Browse** tab lists the
catalog cards; the search matches name, title, summary, and publisher, and a
`#tag` token filters by tag. Each card shows the review pill — **Verified**
for a reviewed vendor, **Community** otherwise — the latest version, the
license, and a status pill when the package is already installed.

Open a card for the detail page: the README, the version list, the
capabilities a plan run reports, the requirements, and the license and
vendor notes.

### 2. Install

Choose **Install {version}**. The dialog reviews the plan before anything lands:

- The **domain map** — each domain the package provides, and the target
  name it lands under. Edit the target when your instance already uses the
  name; a name a live domain holds refuses with `409`.
- The **suggested roles** — composed roles built from the package's
  templates. Tick the ones your people need.
- The templates, apps, and seed rows the package carries.

Confirm, and the install runs as a background job. The dialog polls until it
reports the counters; a failure reports the backend's refusal. When the job
finishes you also get a notification pointing at the package's record.

The CLI form of the same install:

```sh
facet package:install ./crm-b2b-1.2.0.facet-pkg --into crm=crm2 --roles sales_rep
```

The CLI prints the plan screen, installs, and prints the summary. It is the
synchronous operator path — useful for scripted or headless installs.

What one install lands:

| Surface | What happens |
| --- | --- |
| Domains | Each bundle imports fresh under its target name — an install never merges into a live domain. |
| Role templates | Landed with `source` lineage naming the package and version; a name a hand-authored template holds refuses with `422`. |
| Suggested roles | Created composed, from the package's templates. |
| Apps | Registered active with a first deployment; the `host` stays empty for you to assign. |
| Seed data | Reference rows land through the same gates a bundle import applies. |
| The record | One `core.InstalledPackage` document: version, publisher, the domain map, and a fingerprint per installed surface. |

### 3. Upgrade

When the catalog holds a newer release for an installed package, the
**Updates** tab lists it and the card shows **Update to {version}**. Choose
**Upgrade package**, and the dialog shows the dry-run plan:

- The version move, and the oldest version this release upgrades from.
- The **Customized surfaces** section — every surface edited by hand since the
  install. The whole upgrade refuses with `409` while drift exists; confirm the
  partial choice and the drifted surfaces keep their edits while the rest
  upgrades, and the record lands `partially_upgraded`.
- **Role template impact** — per affected role, the lines and tags the new
  template content adds or removes, and whether a role widens.
- The doctypes the release no longer carries, as warnings — never deleted.

```sh
facet package:upgrade ./crm-b2b-1.3.0.facet-pkg --allow-partial
```

### 4. Uninstall

Choose **Uninstall package** on an installed package. The dialog lists what the
teardown removes, and demands an explicit confirmation first — because the
removal is destructive:

- The package's domains are **dropped with their data**. Export any domain
  you may need again before you confirm.
- The package's role templates are detached and deleted; roles that
  followed them become custom and keep their rights.
- The package's apps are disabled — deployments and call history stay.
- The record stays, marked `uninstalled`, so the audit trail shows what was
  installed and when. Installing the same package again reuses it.

The teardown refuses with `409` while a draft branched from one of the
package's domains is open.

```sh
facet package:uninstall crm-b2b
```

## Making your own package

A package starts as a source directory: a `package.yml` manifest, a
`domains/` folder of v2 domain bundles, `role_templates/`, `roles/`
descriptors, `apps/`, `seed/`, and a generated `CHECKSUMS` sheet. Build and
sign it with the CLI:

```sh
facet package:build ./crm-b2b --output ./crm-b2b-1.2.0.facet-pkg
facet package:sign ./crm-b2b-1.2.0.facet-pkg --key ./vendor-private.pem
```

The manifest names the package, pins the compatible Facet range (`facet:`),
lists what it provides and requires, and states the oldest version the
release upgrades from (`migrates_from:`). The build validates the manifest
and the cross-references, stages a clean tree, and writes the checksums.
See [the CLI reference](/reference/cli-facet/) for every `package:*`
command.

## Troubleshooting

### The install answers `413`

The archive is over the upload cap — `packages.max_bytes`, 250 MB by
default.

### The install answers `409` on a domain name

A live domain already holds the target name. Set a different target in the
plan, or pass `--into provided=target` on the CLI.

### The install answers `409` for the package

A live install of the package already exists. Upgrade it instead; the same
package name installs once. An `uninstalled` record re-installs fine.

### The install answers `422` on the Facet range

The package declares a `facet:` range this build does not satisfy. Ask the
vendor for a release that matches your version, or upgrade your instance.

### The install answers `422` on a template name

A hand-authored role template already holds the name. Rename yours or ask
the vendor to rename theirs — package templates never overwrite.

### The upgrade answers `409` on drift

Surfaces were edited by hand since the install. Confirm the partial upgrade
to keep the edits, or revert the hand edits and upgrade whole.

### The marketplace shows no catalog

The registry fetch failed. (An instance without `packages.registry_url`
has no Packages section at all — the entry stays out of Configure and a
typed URL answers `404`.) The installed list and the upload path keep
working; ask the operator to check the registry URL.

## Related

- [Compose roles from templates](/admin/people/role-templates/) — the templates a package lands and the roles composed from them.
- [Control what apps can reach](/admin/apps-access/app-grants/) — the grants a packaged app carries.
- [Move domains with bundles](/build/model/bundles/) — the `domain:export` step to run before an uninstall.
- Internals on GitHub: [packages.md](https://github.com/wearefacet/facet/blob/master/doc/backend/packages.md), [portable-domains.md](https://github.com/wearefacet/facet/blob/master/doc/backend/portable-domains.md).
