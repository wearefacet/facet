# Mock marketplace package sources

The test package for the dev mock marketplace. `config.dev.yml` points
`packages.registry_url` at `http://marketplace.localhost:8787`, Caddy serves
that host from `tmp/registry` (see `caddy/Caddyfile`), and this directory
holds the **sources** the registry files are built from. Everything here is
committed; the build outputs are not — they land in `tmp/` (git-ignored).

## What is here

- `equipment-1.0.0/` — the package **source directory**: one small domain
  (`assets`, doctype `Item`), one `portal` app, and the manifest.
- `equipment-1.1.0/` — the upgrade fixture: the same content, a bumped
  version, and `migrates_from: ">=1.0.0"` in the manifest.
- `scripts/build_package.sh` — builds and signs one archive:
  `facet package:build`, then a deterministic rezip (fixed timestamp, no
  data descriptors — the Crystal zip carries a live clock and data
  descriptors, which breaks the `openssl pkeyutl -rawin` round-trip), then
  the detached Ed25519 signature.
- `scripts/build_registry.sh` — rebuilds `tmp/registry`: copies the
  archives and signatures, collects the readmes, emits `index.json`, and
  signs it.
- `keys/test_key.pem` + `keys/test_pub.pem` — the repository test keypair.
  It is a dev fixture, not a secret: the public half is also inlined in
  `config.dev.yml` → `packages.trusted_keys`, so a locally built and signed
  package installs through the admin UI. Never use it outside your machine.

## Build outputs (all in `tmp/`, git-ignored)

- `tmp/equipment-<version>.facet-pkg` + `.sig` — one archive per version.
- `tmp/registry/` — the static site Caddy serves: `index.json`,
  `index.json.sig`, the archives, their signatures, and `readmes/`.

## Rebuild after editing a source

```sh
sh pkgsrc/scripts/build_package.sh 1.0.0   # build + rezip + sign
sh pkgsrc/scripts/build_registry.sh        # refresh index + signatures
```

`./scripts/dev` builds the registry on start when `tmp/registry/index.json`
is missing. To force a refresh after an edit, run the two commands above,
then restart Caddy (or rerun `./scripts/dev`) so the static server serves
the new files.

## Upgrade fixture

`1.1.0/` exists as a source directory, so a new version needs no copy step:

```sh
sh pkgsrc/scripts/build_package.sh 1.1.0
sh pkgsrc/scripts/build_registry.sh
```

For a version with no source directory, `build_package.sh` copies
`equipment-1.0.0/` and bumps the manifest version first. Add the real
content to the new directory afterwards and commit it.

## Registry server

`./scripts/dev` starts Caddy, which serves `tmp/registry` on
`http://marketplace.localhost:8787`. The backend (Crystal) resolves
`marketplace.localhost` through glibc — on machines where `*.localhost`
does not resolve outside Chromium, add a hosts entry:
`127.0.0.1 marketplace.localhost`. Comment `registry_url` out of
`config.dev.yml` to see the catalog's disabled state.
