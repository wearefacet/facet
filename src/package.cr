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
# - `cli` — `facet package:build` and `facet package:install`.
#
# The upgrade / uninstall services, the registry, and the HTTP surface
# land in the phases that follow (plan §5).

require "./package/constraint"
require "./package/manifest"
require "./package/checksums"
require "./package/archive"
require "./package/rewrite"
require "./package/install"
require "./package/cli"
