# Project release

How a Facet **project** release is cut: bump the version, write the changelog,
push a `v*` tag, and keep every place that names the version in step. This is
the project release, not an npm package release — for a package under
`packages/`, read [`../packages/release.md`](../packages/release.md) instead.

**Files covered:** `shard.yml`, `CHANGELOG.md`, `README.md`,
`docker/compose.ghcr.yml`, `docker/.env.ghcr.example`, `AGENTS.md`,
`.github/workflows/docker.yml`.

## What starts a project release

A `v*` tag (for example `v0.2.4`) runs `.github/workflows/docker.yml`, which
publishes the `X.Y.Z`, `X.Y`, and `latest` image tags. Nothing else is
automatic: every other version string in the tree is written by hand, and
nothing in CI compares them. A stale value is silent until a reader notices.
The README badge sat at `0.2.3` through the `0.2.4` release for exactly this
reason.

## Version locations — the checklist

Run every row before you push the tag. A release is complete only when all
rows match the new `X.Y.Z`.

| # | File | What to change | Example (`0.2.4`) |
| - | ---- | -------------- | ----------------- |
| 1 | `shard.yml` | `version:` — the source of truth for the project version | `version: 0.2.4` |
| 2 | `CHANGELOG.md` | A new `## X.Y.Z — beta (YYYY-MM-DD)` section at the top, with **Deployment notes** | `## 0.2.4 — beta (2026-11-30)` |
| 3 | `README.md` | The `version` badge — a **static** shields.io URL, not a live one | `...badge/version-0.2.4--beta-D9822B...` |
| 4 | `docker/compose.ghcr.yml` | The `FACET_VERSION` example in the header comment | `Pin FACET_VERSION … (for example 0.2.4)` |
| 5 | `docker/.env.ghcr.example` | The `FACET_VERSION` example in the `Release version` comment block | `Pin a release tag in production (for example 0.2.4)` |
| 6 | `AGENTS.md` | The release note in `IMPORTANT NOTES` — list the newest releases and their dates | `… 0.2.3 (2026-11-29) AND 0.2.4 (2026-11-30)` |

After the tag is pushed, the GHCR images carry the tag version automatically
(`docker.yml` reads `github.ref_name`) — no file holds that number.

## Where a version does NOT go

These carry a version string that a release must not touch:

| File | Why it stays | 
| ---- | ------------ |
| `frontend/package.json` (`0.0.1`) | A private workspace package, never published; not the project version. |
| `packages/*/package.json` | npm package versions, independent of the project version — see [`../packages/release.md`](../packages/release.md). |
| `doc/packages/release.md`, `site-docs/.../reference/changelog.md` | `v0.2.3` appears as a **worked example** of project-vs-package version independence. Do not "fix" it. |
| `site-docs/.../admin/install/performance.md` (and `fr/`) | Holds only the **minimum version** for the index and statistics ("0.2.3 or later"). Bump it only when the floor moves, not on every release. The page names no current version. |
| `site-docs/.../admin/keep-running/upgrades.md` (and `fr/`) | Names no version: the release list lives in `CHANGELOG.md`. The `0.2.2` pin example is a format illustration, not the current release. |

## The trap — a static badge

`README.md` does not read `shard.yml`. The badge is a hand-written shields.io
URL (`img.shields.io/badge/version-0.2.3--beta-D9822B`), so it changes only
when someone edits the URL. Treat row 3 as a required edit, not an optional
polish.

## Verify before the tag

Grep the tree for the previous version and confirm every hit is either updated
or is one of the intentional cases above:

```bash
git grep -n '0\.2\.3' -- ':!doc/plans' ':!**/pnpm-lock.yaml'
```

Then confirm the tree, the changelog, and the badge agree:

```bash
grep '^version:' shard.yml
head -8 CHANGELOG.md
grep -n 'badge/version-' README.md
```

All three must name the same `X.Y.Z` before `git tag vX.Y.Z`.

The seed-corpus gate must also pass: `crystal spec spec/doctype/seed_upgrade_spec.cr`. It compares the corpus against the latest `v*` tag and fails when a seed would fail the boot reconcile on an upgraded database. A shallow clone needs `git fetch --tags` first.

## Push one tag per push

GitHub creates no push event when a single push carries more than three tags. A batch push of four or more tags starts no workflow — the tags land, but `docker.yml` never runs. Push the project tag on its own:

```bash
git push origin vX.Y.Z
```

To recover a tag that started no run, delete it and push it again alone (`git push origin :refs/tags/vX.Y.Z`, then `git push origin vX.Y.Z`). `workflow_dispatch` does not help: it moves no channel tag.
