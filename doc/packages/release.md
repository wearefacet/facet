# npm package release

How the npm packages under `packages/` reach the npm registry: a maintainer bumps the version, pushes one git tag, and one GitHub Actions workflow runs the gates, builds the package, publishes it to npm with provenance, and opens the GitHub Release.

The project version (`shard.yml`) and the npm package versions move **independently**. A project release (`v0.2.3`) says nothing about `@facetapp/cli`. Never infer a package version from the `CHANGELOG.md` heading.

## Source files

| File | Role |
| ---- | ---- |
| `packages/*/package.json` | The one place a package version lives. The `version` field is what npm publishes and what the tag must match. |
| `.github/workflows/release-npm.yml` | The release workflow — tag mapping, guard, gates, build, smoke, publish, GitHub Release |
| `shard.yml` | The project (backend) version — separate from every npm package version |
| `CHANGELOG.md` | The project release notes. Not the source of truth for a package version. |

## Where to bump the version

Bump the `version` field in the package's own `package.json` — and nothing else:

| Package | File to edit | Tag to push |
| ---- | ---- | ---- |
| `@facetapp/cli` | `packages/cli/package.json` | `cli-v<version>` |
| `@facetapp/sdk` | `packages/sdk/package.json` | `sdk-v<version>` |
| `@facetapp/chat` | `packages/chat/package.json` | `chat-v<version>` |

Do **not** bump `shard.yml` or add a `CHANGELOG.md` heading for a package-only fix. Those track the project release, not the package.

Rules:

- **Pick the next version from npm, not from git tags.** A tag whose release never landed leaves a gap on npm (see `cli-v0.2.2` below). Read the published version first (next section) and bump from that.
- **A published version is immutable.** npm rejects a second publish of the same version. A fix to published code needs a new patch version.
- **A prerelease carries a `-suffix`** (`0.1.0-beta.3`). It publishes under the `beta` dist-tag and never becomes `latest`.

## How to confirm the version (and avoid confusion)

Run these three checks before you bump. They answer "what is really out there?" without guessing from tags or the changelog.

```bash
# 1. What is published, and what does `latest` point at?
npm view @facetapp/cli version dist-tags

# 2. What does the working tree say (the value you are about to tag)?
node -p "require('./packages/cli/package.json').version"

# 3. What tags exist, and which version does each tag actually carry?
git tag -l 'cli-v*' --format='%(refname:short) -> %(objectname:short)'
git show cli-v0.3.0:packages/cli/package.json | node -p "JSON.parse(require('fs').readFileSync(0,'utf8')).version"
```

The three must line up before a release:

- `package.json` `version` equals the tag you are about to push.
- The tag does not already exist.
- That version is **not** already on npm.

A tag is **not** proof of a release. `cli-v0.2.2` exists and its commit says `0.2.2`, yet `0.2.2` is absent from npm — the tag was pushed and the staged release was never approved. That is why the bump reads npm, not the tag list.

The registry does not follow the project changelog either. There is a `## 0.2.3` project release in `CHANGELOG.md`, but no `@facetapp/cli@0.2.3` on npm. When a `CHANGELOG.md` section names a package version, treat that sentence as prose, not as a fact — confirm it with `npm view`.

## Release flow

After the version-bump PR merges, a maintainer cuts each package release with two commands (one pair per package):

```bash
git tag cli-v<version>
git push origin cli-v<version>
```

The tag version must equal the `version` in the package's `package.json`. The workflow checks this before any gate runs, so a tag without a version bump fails fast and publishes nothing.

**Push one tag per `git push`.** GitHub creates no push event when a single push carries more than three tags, so a batch push of four or more tags starts no workflow at all — the tags land, but nothing publishes. Push each tag on its own line. To recover a tag that started no run, delete it and push it again alone:

```bash
git push origin :refs/tags/cli-v<version>
git push origin cli-v<version>
```

A publish run holds the repo-wide `release-npm` concurrency group. A second tag pushed while a publish runs waits; a third replaces the waiting one and cancels it. Push the next tag only after the previous run finishes.

## Tag namespace

One tag starts exactly one release pipeline. Each npm package owns a tag prefix, and the workflow maps the prefix to the package directory (one `case` row per package, at the top of the workflow):

| Tag | Package | Dist-tag |
| ---- | ---- | ---- |
| `sdk-v*` | `@facetapp/sdk` (`packages/sdk`) | `latest` |
| `chat-v*` | `@facetapp/chat` (`packages/chat`) | `latest` |
| `cli-v*` | `@facetapp/cli` (`packages/cli`) | `latest` |

A version that contains a `-` (for example `0.1.0-beta.3`) is a prerelease. It publishes under the `beta` dist-tag and never becomes `latest`.

## Current registry state

Last confirmed on 2026-12-05. Re-run the confirmation commands above before relying on this table.

| Package | `package.json` | On npm (`latest`) | Also published | Dist-tags |
| ---- | ---- | ---- | ---- | ---- |
| `@facetapp/cli` | `0.3.2` | `0.3.1` | `0.0.0-stage`, `0.0.1`, `0.1.0`, `0.2.0`, `0.2.1`, `0.3.0` | `latest` |
| `@facetapp/sdk` | `0.2.0` | `0.1.0` | `0.0.0-stage`, `0.1.0-beta.1`, `0.1.0-beta.2` | `latest`, `beta` |
| `@facetapp/chat` | `0.1.2` | `0.1.1` | `0.0.0-stage`, `0.1.0-beta.2`, `0.1.0` | `latest`, `beta` |

`@facetapp/cli` is ahead of the registry: `package.json` says `0.3.2`, the published `latest` is `0.3.1`. The gap is expected — `0.3.2` is bumped and waiting for its `cli-v0.3.2` tag.

`@facetapp/sdk` is ahead of the registry: `package.json` says `0.2.0`, the published `latest` is `0.1.0`. The gap is expected — `0.2.0` is bumped and waiting for its `sdk-v0.2.0` tag.

`@facetapp/chat` is ahead of the registry: `package.json` says `0.1.2`, the published `latest` is `0.1.1`. The gap is expected — `0.1.2` is bumped and waiting for its `chat-v0.1.2` tag.

`cli-v0.2.2` is a tag with no npm release. Do not reuse `0.2.2`; bump past it from `latest`.

## Workflow steps

| Step | What it does |
| ---- | ---- |
| Map tag | The tag prefix selects the package directory; an unknown prefix fails |
| Guard | Tag version must equal the `package.json` `version`; a prerelease selects the `beta` dist-tag |
| Install | `pnpm install --frozen-lockfile` (pnpm 10, Node 22) |
| Gates | `pnpm lint`, `pnpm check`, `pnpm test` — the release runs its own gates and does not depend on a previous CI run |
| Build | `pnpm build` (`tsc`; `vite build` + `tsc` for chat) — `dist/` is gitignored, so the tarball needs a fresh build |
| Smoke | CLI start (`node dist/index.js --help`, cli only); `npm pack --dry-run` with a file-list check (all packages) |
| Publish | Upgrade npm to `^11`, then `npm stage publish --access public --tag <dist-tag>` |
| GitHub Release | `gh release create --verify-tag --generate-notes` |

The publish is **staged**: the trusted publisher allows staging, not direct publish. A maintainer approves the version in the npm console (**Staged Packages** tab) and it goes live. A tag whose release is never approved leaves the version off npm — the `cli-v0.2.2` gap.

Approval normally carries the `--tag` given to `npm stage publish`, so `latest` already points at the new version once it goes live. Check before re-applying:

```bash
npm view @facetapp/cli dist-tags
```

If `latest` still names the previous version, re-apply the dist-tag:

```bash
npm dist-tag add @facetapp/cli@<version> latest
```

The tarball check allows only `dist/`, `README.md`, and `LICENSE` (npm always adds `package.json`), and requires `dist/index.js` — the entry point.

## Auth — npm trusted publishing

The workflow holds no npm token. The publish runs through OIDC trusted publishing with `id-token: write`:

- Requires npm ≥ 11.15.0 (staged publishing) and Node ≥ 22.14.0. The workflow installs `npm@^11` before the publish step.
- Provenance is generated automatically on publishes from GitHub Actions. No flag is needed.
- Fallback: a granular automation token in the `NPM_TOKEN` secret, with `--provenance` on the publish command.

## One-time npm setup

All three packages are already on npm, so their trusted publishers are configured and a release needs only a version bump and a tag. The sequence below applies to a **new** package. A trusted-publisher configuration expires 2 days after creation without a first publish, and its settings page exists only after the package is on npm.

1. One maintainer runs the first publish by hand from the package directory: `npm publish --access public` (2FA). This puts the package on npm. For a first publish this is the only way — the trusted-publisher settings page does not exist yet.
2. Configure the trusted publisher in the npm console: Packages → the package → Settings → Trusted publishing. Fill in the GitHub organization (`wearefacet`), the repository (`facet`), and the workflow filename `release-npm.yml`. Select **Allow npm publish**. The fields are case-sensitive and npm does not validate them at save — a typo shows up only at publish time.
3. Push a rehearsal prerelease tag within 2 days of the configuration. The first workflow publish validates the configuration before it expires.

Recommended hardening: in the npm console, package settings → Publishing access → require two-factor authentication and disallow tokens (trusted publishers keep working through OIDC). In GitHub, a tag ruleset that limits `cli-v*` (and `sdk-v*`, `chat-v*`) pushes to maintainers.

## Failure handling

- Every step before publish is safe to re-run: delete the tag and push it again.
- A tag that reached the staging step but was never approved leaves the version unpublished. Bump past it — npm keeps the version number free because nothing went live, but re-tagging the same version confuses the tag history. Prefer the next patch.
- After a successful publish, npm rejects a second publish of the same version. That rejection is the backstop against a double release.
- If only the GitHub Release step fails, create the release by hand. Never re-tag a published version.
