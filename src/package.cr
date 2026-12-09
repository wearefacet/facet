# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Namespace root for marketplace packages (plan:
# `doc/plans/marketplace-v1.md`).
#
# A **package** is a versioned, signed unit an administrator installs
# into a Facet instance in one action: one or more unchanged
# `format_version: 2` domain bundles plus role templates, suggested
# roles, hosted apps, and seed reference data, wrapped in a manifest and
# an integrity sheet.
#
# One concept per file:
#
# - `constraint` — the version-range grammar shared by the manifest's
#   `facet` and `migrates_from` fields.
# - `manifest` — the `package.yml` schema and its strict parser.
# - `checksums` — the `CHECKSUMS` sha256 sheet: compute, write, verify.
# - `archive` — the `.facet-pkg` zip (and directory) reader, the
#   `Envelope` model, the cross-reference validation, and the staging /
#   zip writers the build uses.
# - `rewrite` — the rename rewriting for the envelope's own surfaces
#   (app grants, seed documents); the domain bundles rewrite inside
#   `Portable::Import`.
# - `install` — the fresh-install service: verify, one outer transaction
#   over the bundles, templates, roles, apps, seeds, and the
#   `core.InstalledPackage` record.
# - `install_job` — the background `package_install` handler the HTTP
#   enqueue route stages.
# - `upgrade` — the version-bump service: fingerprint drift detection,
#   plan (dry run), fresh domains, relaxed multi-gap version gate in
#   package mode, and the same one-transaction merge as the install.
# - `uninstall` — the teardown service: drop the domains, detach and
#   delete the templates, disable the apps, mark the record.
# - `signature` — Ed25519 detached signatures over the archive bytes
#   (`<archive>.sig`, one base64 line; `openssl` subprocess).
# - `registry` — the remote catalog: signed `index.json`, package and
#   signature fetch, sha256 + signature verification on download.
# - `records` — reads on `core.InstalledPackage` (the install ledger).
# - `routes` — the HTTP surface: catalog, plan, install, upgrade,
#   uninstall, and the requester-scoped status route.
# - `cli` — `facet package:build` / `package:sign` / `package:install`
#   / `package:upgrade` / `package:uninstall`.
#
# Package dependencies across packages are out of scope for v1
# (`requires.domains` by name only — plan §7).

require "./package/constraint"
require "./package/manifest"
require "./package/checksums"
require "./package/archive"
require "./package/rewrite"
require "./package/signature"
require "./package/registry"
require "./package/records"
require "./package/install"
require "./package/install_job"
require "./package/upgrade"
require "./package/upgrade_job"
require "./package/uninstall"
require "./package/uninstall_job"
require "./package/routes"
require "./package/cli"
