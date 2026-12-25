# @facetapp/cli

Command-line interface for [Facet](https://github.com/wearefacet/facet). It deploys a static build folder as a new revision of a Facet app, lists and activates revisions, and manages sign-in.

No install step is required. Run it through pnpx at the latest release:

```
pnpx @facetapp/cli@latest <command>
```

Requires Node 20 or newer.

## Quick start

```
npm install -g @facetapp/cli
facet-cli dev:install
```

`dev:install` creates a complete dev instance in the current folder — the GHCR stack in dev mode, a generated `.env`, `config.dev.yml`, `facet.config.json`, and a git repo — then starts it, seeds the known dev admin, and fetches your API key. No repository clone and no local toolchain: Docker with Compose is the only prerequisite.

Re-run it whenever something breaks: it repairs the stack and keeps your data. `dev:status` tells you what is running, `dev:stop` stops it, and `dev:install --reset` wipes it and starts over.

For an app deploy project instead, the manual path is:

```
pnpx @facetapp/cli init
pnpx @facetapp/cli connect
pnpx @facetapp/cli apikey --set -
pnpx @facetapp/cli deploy --note "first build"
```

`init` asks for the app slug, the build folder, and the instance URL, then writes `facet.config.json`. Without a terminal, pass the answers as flags or pipe them on stdin (see [init](#init)). `connect` signs in and prints how to create and store a project API key. Create a user-owned key in the web UI (Settings → API keys), then store it with `apikey --set -` and paste it. `deploy` uses the stored project API key and uploads the build folder as a new revision, then activates it. The CLI login session is app-scoped and cannot deploy, so deploy needs that stored API key.

## Using the CLI from an agent

An agent (Claude Code, a cloud sandbox, a devcontainer, an SSH session) often holds no browser and no interactive stdin. Three recipes cover it:

**1. Local dev stack — no browser, no prompts:**

```sh
facet-cli dev:install --yes
# or, on an existing stack:
facet-cli dev:key
```

`dev:install` mints the dev key through the backend container itself (`facet keys:create`) — no browser opens. Re-run `dev:key` when the key expired; `--force` replaces a still-valid one.

**2. Remote instance — one human approval in any browser:**

```sh
facet-cli connect --url https://facet.example.tld --device --no-wait --json
# show the user_code and verification URL to the human
facet-cli connect --device --resume
```

`--no-wait` prints the sign-in URL and code, saves the pending state, and exits at once — it never blocks. The human opens the URL on any device, signs in, and approves; the browser needs no network path to the agent's host. `--resume` then polls and finishes; it prints the web UI page for a key and the `apikey --set -` command (recipe 3). A resume that runs out of time exits 3 with `Still waiting for approval.` — run the same command again.

**3. Key made by a human in the web UI:**

```sh
facet-cli apikey --set -
```

Reads the key from stdin (keeps it out of shell history), validates it against the instance, and stores it in `.facet.local.json`.

Agents that wrap the CLI can set `FACET_LOGIN_FLOW=device` to select the device flow without the flag.

## Configuration — `facet.config.json`

`init` writes this file at the project root. The CLI reads it from the working directory.

```json
{
	"app": "myapp",
	"outDir": "dist",
	"spa": true,
	"targets": {
		"staging": { "url": "https://staging.facet.example.tld" },
		"prod": { "url": "https://facet.example.tld" }
	},
	"defaultTarget": "staging"
}
```

| Field           | Required | Meaning                                                             |
| --------------- | -------- | ------------------------------------------------------------------- |
| `app`           | deploy   | The app slug on the Facet instance, for example `myapp`.            |
| `outDir`        | deploy   | The build folder to upload, relative to the project root.           |
| `spa`           | no       | Whether the deployment serves as a single-page app. Default `true`. |
| `targets`       | no       | Named Facet instances. Each carries one `url`.                      |
| `defaultTarget` | no       | The target used when no `--target` flag is passed.                  |

`app` and `outDir` are needed only by the deploy-family commands (`deploy`, `releases`, `rollback`). `connect`, `login`, `host`, `apikey`, and `whoami` read the target alone, so a targets-only config — as `dev:install` writes — works with them.

Pick a target with `--target <name>`. Without the flag the CLI uses `defaultTarget`; with neither, the command fails and lists the available targets.

## Sign-in model

`login` runs the OAuth authorization-code flow with PKCE (S256): the CLI resolves its own client registration through `GET /OAuth/client-info`, starts a one-shot loopback server, opens the browser at the consent screen, and exchanges the code at the token endpoint. The session lands in `~/.config/facet/auth.json` (mode 600; `$XDG_CONFIG_HOME` is respected), one entry per instance URL. `--device` replaces the loopback callback with the RFC 8628 device grant — the approval happens in a browser on any device, so the CLI host needs no browser and no inbound network path (see [Using the CLI from an agent](#using-the-cli-from-an-agent)).

Access tokens are short-lived. The CLI refreshes a stored session only when it is near expiry or after a 401 — never eagerly, because the server enforces a refresh floor. Rotated refresh tokens are stored back at once.

For CI and automation, skip the browser flow and set `FACET_TOKEN` to an access token. The CLI resolves the bearer token in this order: `FACET_TOKEN`, the stored project API key in `.facet.local.json`, then the stored CLI session. A stored key wins over the session because the login session is app-scoped and cannot deploy. The environment token wins over any stored credential and is never refreshed — when it expires, the run fails with a re-login hint.

## Commands

### dev:install

```
pnpx @facetapp/cli dev:install [--dir <path>] [--hostname <name>] [--port <n>]
                              [--watch <dir>|--no-watch] [--no-start] [--no-key]
                              [--force] [--reset] [--yes]
```

Takes a folder to a running dev instance, and repairs an existing one:

1. Checks Docker with Compose, and that the HTTPS port is free.
2. Asks the public hostname (default `facet.localhost`), the HTTPS port (default `3443`), and which folder holds your own doctypes (default `domains`). `--yes` takes every default without prompting.
3. Writes `compose.yml`, `config.dev.yml`, `.env` (generated secrets, mode 600), `Caddyfile.prod`, `facet.config.json`, `.facet-stack.json`, `.gitignore`, and the doctype folder. Runs `git init` when the folder is not already in a repository.
4. Starts the stack (`docker compose up -d --wait`) and seeds the known dev admin (`db_reset --yes seed:dev`).
5. Prints the URL and the credential `admin@example.tld` / `admin`, then mints the API key through the backend container (`docker compose run --rm -T backend keys:create … --json`). No browser opens. When `.facet.local.json` already holds a valid key for this instance, the CLI keeps it.

**Re-running is safe.** The command keeps the secrets in `.env` and seeds only once per stack, so a repair never touches your data. A run that failed part-way resumes at the step that failed.

| Flag           | Effect                                                                | Data                     |
| -------------- | --------------------------------------------------------------------- | ------------------------ |
| _(none)_       | Repair: reuse secrets, converge containers, seed only if never seeded | Kept                     |
| `--force`      | Pull images and recreate containers                                   | **Kept**                 |
| `--reset`      | Delete containers, volumes, and the database, then rebuild and reseed | **Lost**, confirms first |
| `--no-start`   | Write the stack files only                                            | —                        |
| `--no-key`     | Skip the API key                                                      | —                        |
| `--dir <path>` | Folder that holds the stack (default: current directory)              | —                        |

`--reset` never touches your doctype folder: that holds your YAML, not stack state.

Each folder gets its own Compose project (`COMPOSE_PROJECT_NAME` in `.env`), so several stacks can run side by side — give each one its own `--port`.

The generated `facet.config.json` targets the instance (`defaultTarget: dev`), so `connect`, `apikey`, and `whoami` work at once. It carries no `app` — this sets up the Facet environment, not an app deploy; add an app slug with `init` or by hand when you deploy a build.

The dev credential is for throwaway local data only — the platform refuses `seed:dev` in production.

### dev:key

```
pnpx @facetapp/cli dev:key [--dir <path>] [--force] [--role <name>]
```

Mints the dev admin's API key for an existing dev stack — the same backend mint `dev:install` runs, on demand. Exits failing when the folder holds no dev stack or the stack is not running. When the stored key still validates against the instance, the command prints `Kept the stored API key <prefix>.` and changes nothing; `--force` mints a fresh key anyway. `--role <name>` pins the key to another role the dev admin holds.

### dev:status

```
pnpx @facetapp/cli dev:status [--dir <path>]
```

Prints the project name, URL, seed time, doctype folder, service health, and volumes. It changes nothing. The exit code is `1` when the stack is absent or a service is unhealthy, so scripts can gate on it.

### dev:stop

```
pnpx @facetapp/cli dev:stop [--dir <path>] [--remove]
```

Stops the stack and keeps every volume, so `dev:install` starts the same data again. `--remove` removes the containers too, still keeping the volumes. To wipe data, use `dev:install --reset`.

`setup-dev` remains available as a hidden alias for `dev:install`.

### init

```
pnpx @facetapp/cli init [--yes] [--app <slug>] [--build <dir>] [--server <url>]
```

Writes `facet.config.json`. Offline safe: with no stored session for the instance, the config is written and the command stops. With a stored session, the app is read by slug; when it does not exist yet, the CLI offers to create it (needs `write` on `app.App`). A created app is a draft — activate it in the dashboard before the first deploy.

Without a terminal, pass the answers as flags, or pipe them on stdin as three lines (app slug, build folder, instance URL):

```
printf 'myapp\ndist\nhttps://facet.example.tld\n' | pnpx @facetapp/cli init
```

`--build` defaults to `dist`. When `--server` is omitted, no target is written and the app check is skipped. `--yes` makes the run non-interactive: it skips the answer prompts and creates a missing app without asking.

### connect

```
pnpx @facetapp/cli connect [--target <name>] [--url <url>] [--json]
                          [--device] [--no-wait] [--resume] [--timeout <seconds>]
```

Signs in and stores the session, then prints how to store a project API key. The CLI signs in through the `facet-cli` OAuth app, so the session is app-scoped: the backend refuses it on the self-service key routes, so `connect` cannot mint a key and never writes `.facet.local.json`.

The command prints the web UI page (`<instance>/Settings/api-keys`) and the storage command:

```sh
pnpx @facetapp/cli apikey --set -
```

Create a user-owned key with the role you need on that page, then paste it into the command. Without a `facet.config.json`, pass the instance with `--url <url>` — this removes the `Facet URL` prompt for agents, and the printed hint adds `facet-cli init` first because `apikey` reads the config. `--json` prints one result object (`{instance, account, role, api_keys_url, next}`) instead of text lines; the raw key is never in it.

The web UI refuses a key when the role is not assigned to you or its `connectivity` excludes the `api` channel. Each project keeps its own key, so several Facet setups can live side by side.

**Device sign-in.** `--device` swaps the browser callback for the device code flow: the CLI prints a URL and an 8-character code, you open the URL on any device, sign in, and approve, and the CLI polls until the answer lands. Use it when the browser runs on another machine. `--no-wait` prints the URL and code and exits at once (with `--json`: one object with `user_code`, `verification_uri`, `verification_uri_complete`, `expires_at`); `--resume` finishes a started flow. See [Using the CLI from an agent](#using-the-cli-from-an-agent).

A prompt with no terminal behind it fails with exit 2 instead of hanging: with stdin closed in a folder without `facet.config.json`, `connect` prints the `Facet URL` question it cannot ask and names `--url <url>`.

### apikey

```
pnpx @facetapp/cli apikey [--target <name>] [--set <key>]
```

Prints the stored API key for the resolved target on stdout — nothing else — so a shell can inline it:

```sh
curl -H "Authorization: Bearer $(pnpx @facetapp/cli apikey)" https://facet.example.tld/Api/hr/Employee
```

Fails (non-zero exit) when no key is stored or the stored key has expired. Create a new key in the web UI (Settings → API keys) and store it with `apikey --set -`.

`--set <key>` stores a key a human made in the web UI (Settings → API keys) and hands over — the storage step `connect` prints. `--set -` reads the key from stdin, so it stays out of shell history:

```sh
pnpx @facetapp/cli apikey --set -
```

The CLI validates the key with `GET /Api/iam/me` before storing — an invalid key stores nothing — and prints `Stored API key <prefix> (role <role>).` The key itself is never echoed.

### host

```
pnpx @facetapp/cli host [--target <name>]
```

Prints the instance URL for the resolved target on stdout — nothing else, no trailing slash — so a shell can inline it next to `apikey`:

```sh
curl "$(pnpx @facetapp/cli host)/Api/hr/Employee" \
  -H "Authorization: Bearer $(pnpx @facetapp/cli apikey)"
```

Reads `facet.config.json` only; it does not contact the instance.

### login

```
pnpx @facetapp/cli login [--target <name>] [--device] [--no-wait] [--resume] [--timeout <seconds>]
```

Runs the browser sign-in round-trip against the configured target, without offering an API key. Without a config file the command asks for the instance URL. `--device` uses the device code flow (see [connect](#connect)); `--no-wait` / `--resume` split it for agents, exactly as in `connect`.

### logout

```
pnpx @facetapp/cli logout [--target <name>]
```

Removes the stored session for the instance. Idempotent.

### whoami

```
pnpx @facetapp/cli whoami [--target <name>]
```

Prints the instance, the account behind the stored token, the active role, and the app's active revision.

### discover

```
pnpx @facetapp/cli discover [--app <slug>] [--role <id>] [--out <file>] [--target <name>]
```

Fetches the app's data cross-section: the permissions the credential holds through the app, the app's declared grants with their per-role activity, and the schema of every doctype the credential can reach — fields the role cannot see removed, named actions cut to the granted ones. Default slug is `app` from `facet.config.json`; default output is the JSON payload on stdout.

`--out <file>` writes the payload to a file with the response's `ETag` at the top level. Every later run sends that ETag back; the instance answers `304` when nothing changed, the command prints `unchanged`, and the file stays as it is. A coding agent can run `discover` before every build step at almost no cost:

```
pnpx @facetapp/cli discover --out facet.schema.json
```

An app-scoped credential pins its own role; `--role` is for a user session that holds more than one.

### deploy

```
pnpx @facetapp/cli deploy [--target <name>] [--note <text>] [--no-activate]
```

Loads the config, walks `outDir` (skipping `node_modules`, `.git`, and `.DS_Store`; rejecting symbolic links and any entry whose real path resolves outside `outDir`), resolves the app slug to its id, and uploads one multipart request. The new revision is activated by default; `--no-activate` uploads it dormant. Prints the assigned revision and the app URL — its scheme and port follow the instance URL. `deploy` uses the stored project API key when one exists; the CLI login session is app-scoped and the backend refuses it on deploy.

### releases

```
pnpx @facetapp/cli releases [--target <name>]
```

Lists the app's deployments, newest revision first. The active one carries a `*`.

### rollback

```
pnpx @facetapp/cli rollback <revision> [--target <name>]
```

Points the app's `active_deployment` at the deployment with the given revision. Unknown revision numbers fail with the list of known ones.

## Error messages

| Message                                                   | Cause and next step                                                                                                          |
| --------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `No facet.config.json in <root>`                          | No config file. Run `init` or `cd` into the project.                                                                         |
| `facet.config.json is not valid JSON`                     | Fix the JSON syntax.                                                                                                         |
| `has no "app"/"outDir" value`                             | Fill the missing field in `facet.config.json`.                                                                               |
| `Unknown target "x"… Available targets: …`                | `--target` or `defaultTarget` names nothing. Use a listed name.                                                              |
| `No stored session for <instance>`                        | Not signed in. Run `login`.                                                                                                  |
| `Run "pnpx @facetapp/cli login" to sign in again.`        | The session expired or was revoked, and refresh failed. Sign in again.                                                       |
| `No app with slug "x" on <instance>`                      | The config's `app` slug matches no app on the instance. Create it or fix the slug.                                           |
| `init needs answers` / `init needs an app slug`           | No terminal, no flags, and no piped stdin. Pass `--app`, pipe the answers, or run in a terminal.                             |
| `Cannot ask "…" — stdin is not a terminal. …`             | A prompt had no terminal behind it (exit 2). Pass the flag the message names, or run in a terminal.                          |
| `Still waiting for approval. Run the same command again.` | The device sign-in (`--resume`) hit its timeout (exit 3). The pending state is kept; run the same command to keep waiting.   |
| `The sign-in code expired before approval. …`             | The 10-minute device window passed. Start again with `--device --no-wait`.                                                   |
| `The sign-in request was denied on the approval page.`    | The human chose Deny. Start again when you have a willing approver.                                                          |
| `Docker with Compose is required`                         | `dev:install` needs Docker. Install it and retry.                                                                            |
| `Port 3443 is already in use`                             | Another program holds the port. Pick another with `--port <n>`.                                                              |
| `has no usable POSTGRES_PASSWORD`                         | The stack `.env` lost its secret. Run `dev:install --reset`, or delete the folder and retry.                                 |
| `Reset cancelled`                                         | `--reset` asked before deleting data and the answer was no. Nothing changed.                                                 |
| `No API key stored for <instance>`                        | `apikey` found no key in `.facet.local.json`. Create a key in the web UI and store it with `apikey --set -`.                 |
| `The stored API key … expired`                            | The key's `expires_at` passed. Create a new key in the web UI and store it with `apikey --set -`.                            |
| `The build folder "x" does not exist`                     | `outDir` points at a missing folder. Check the config.                                                                       |
| `holds no files to deploy`                                | The build folder is empty. Build first.                                                                                      |
| `contains a symbolic link "x"`                            | The build folder holds a symbolic link. Remove it or replace it with a regular file or directory.                            |
| `HTTP 422 from /Api/app/…/deploy: …`                      | The server refused the upload — usually a draft/disabled app or a rejected file path.                                        |
| `HTTP 403 from /Api/app/…/deploy: Forbidden`              | The credential is the app-scoped CLI login session. Store a user-owned API key with `apikey --set -` and run `deploy` again. |
| `Cannot reach <instance>`                                 | Network failure. Check the URL and connectivity.                                                                             |

## Development

**pnpm only.** This package ships a `pnpm-lock.yaml` and no `package-lock.json` — do not run `npm install` / `npm run build` here; npm cannot read the lockfile and the result is not supported. Use pnpm (`pnpm install`, then):

```
pnpm check   # type-check
pnpm test    # vitest
pnpm build   # emit dist/
pnpm start   # rebuild, then run dist/index.js — a stale dist/ cannot run
pnpm dev     # the same rebuild-then-run entry for a checkout session
```

`pnpm start` / `pnpm dev` rebuild before every run, so a checkout's
`dist/` can never go stale against `src/` (B-334). Every distribution
channel (git, Docker, npm) already rebuilds fresh; these scripts cover
the local prebuilt case.
