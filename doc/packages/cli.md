# CLI — `@facetapp/cli`

The command-line interface for app developers: it deploys a static build folder as a new revision of a `app.App` document, lists and activates revisions, and manages sign-in against a Facet instance's OAuth authorization server. It is a standalone npm package, separate from the SvelteKit frontend and the Crystal backend.

Publishing the package to npm is a separate concern: see [`release.md`](release.md).

## Source files

All paths are relative to `packages/cli/`:

| File | Role |
| ---- | ---- |
| `src/index.ts` | Commander program: the commands, one error boundary per action |
| `src/commands/context.ts` | Config + target resolution into a `CommandContext`; readline prompts with the non-TTY guard (`PromptError`) |
| `src/commands/init.ts` | `facet.config.json` writer; flag, piped-stdin, and interactive answers; app lookup + create offer |
| `src/commands/setup-dev.ts` | `dev:install` (alias `setup-dev`): create or repair the GHCR dev stack, seed the dev admin once, mint the API key through the backend CLI |
| `src/commands/dev-key.ts` | `dev:key`: mint (or `--force` re-mint) the dev admin's API key on an existing dev stack |
| `src/commands/dev-status.ts` | `dev:status`: read-only report of project, URL, seed time, service health, and volumes; exit `1` when absent or unhealthy |
| `src/commands/dev-stop.ts` | `dev:stop`: stop the stack, keeping every volume (`--remove` drops the containers too) |
| `src/commands/connect.ts` | `connect`: sign in (loopback or device flow), then print how to create and store a project API key (the app-scoped CLI session cannot mint one) |
| `src/commands/apikey.ts` | `apikey`: print the stored project API key for shell substitution; `--set` stores a key made in the web UI |
| `src/commands/host.ts` | `host`: print the resolved target's instance URL for shell substitution |
| `src/commands/login.ts` | Command wrapper around the OAuth flow in `src/login.ts` |
| `src/commands/logout.ts` | Stored-session removal |
| `src/commands/whoami.ts` | Session profile + active revision readout |
| `src/commands/discover.ts` | `discover`: fetch the app's data cross-section (stdout JSON or an ETag-revalidated `--out` file) |
| `src/commands/deploy.ts` | Build-folder walk, multipart upload, revision printout |
| `src/commands/releases.ts` | Deployment list with the active marker |
| `src/commands/rollback.ts` | `active_deployment` PATCH by revision |
| `src/api.ts` | `fetch` wrapper, error mapping, 401 refresh-and-retry, typed API surface |
| `src/auth.ts` | `~/.config/facet/auth.json` storage, `FACET_TOKEN` precedence, refresh; the pending-device state file for the two-step device flow |
| `src/keyfile.ts` | `.facet.local.json` storage — per-folder user API keys, mode 600 |
| `src/config.ts` | `facet.config.json` load + validate + target resolution |
| `src/devcompose.ts` | Pure builders for the `dev:install` stack files (compose, `.env`, `config.dev.yml`, Caddyfile, facet config, gitignore, stack marker) and the per-folder compose project name |
| `src/deploy.ts` | Build-folder walk (rejects symlinks and entries resolving outside the root) + multipart body builder |
| `src/login.ts` | OAuth flows: PKCE loopback flow and the RFC 8628 device flow (request, poll, `slow_down` back-off), shared login tail |

User-facing documentation lives in [`packages/cli/README.md`](../../packages/cli/README.md) — it ships in the npm tarball. This doc covers the module layout and the contracts behind it.

## Layering

```
commands ──> api.ts ──> auth.ts      (token resolution + refresh)
    │            │
    │            └──> fetch (one request; 401 → refresh → retry once)
    ├──> deploy.ts (walk + multipart)
    └──> login.ts  (OAuth + PKCE + loopback server)
```

- `config.ts` and `deploy.ts` are pure logic with no network access; they carry the strictest tests.
- `auth.ts` owns the session file. Every command resolves its bearer token through `currentToken`: `FACET_TOKEN` first, then the stored session, refreshed only near expiry (the server enforces a refresh floor — eager refresh is a `slow_down` rejection).
- `api.ts` wraps one `fetch` per request, maps error bodies into `ApiError` (`error` name + joined `details[].message`), and retries once through `refreshSession` on a 401. A 401 after a failed refresh raises `AuthError` with the re-login hint.
- `discovery` in `api.ts` keeps its own exchange (it still resolves the token through `currentToken` and refreshes once on a 401) because `requestJson` maps every non-2xx to an `ApiError` — and a `304` is a valid discovery answer, not a failure. It returns `null` on a `304`; `discover --out` then leaves the stored file untouched and prints `unchanged`.
- `login.ts` resolves the CLI's own registration through `GET /OAuth/client-info?slug=facet-cli` (public route on the backend), then signs in. The default flow is authorization code + PKCE S256 against a one-shot loopback server on an ephemeral `127.0.0.1` port. `--device` (or `FACET_LOGIN_FLOW=device`) runs the RFC 8628 device grant instead: the CLI prints a verification URL, the user approves on any browser, and the CLI polls the token endpoint. Sessions are keyed by instance URL.

## Dev environment (`dev:install`)

`dev:install` takes a folder to a running dev instance without a repository clone. It writes the image-only stack in dev mode, starts it, seeds the known dev admin, and fetches the user's API key. The Facet environment is the target — no app deploy is set up, so the generated `facet.config.json` carries `targets` only. `app` and `outDir` are deploy-only: `loadConfig` accepts a config without them, and the deploy-family commands (`deploy`, `releases`, `rollback`) enforce them through `requireDeployConfig`. The API-key step therefore works on a targets-only dev config.

The command is idempotent. Re-running it repairs a broken stack and keeps the data:

- **Secrets come from the existing `.env`.** Postgres bakes the password into `pg-data` at first init, and `secrets.master_key` decrypts values already stored in the database, so rotating either would break a started stack. A `.env` whose `POSTGRES_PASSWORD` is missing fails loud instead of silently generating a new one.
- **The seed runs once.** `db_reset` drops the database, so a `.facet-stack.json` marker records `seededAt` after the first successful seed. A run that died before the seed leaves no `seededAt`, so the next run resumes there. `--reset` clears the marker and reseeds.
- **Containers converge.** `docker compose up -d --wait` is idempotent; `--force` adds `pull` and `--force-recreate`.
- **Each folder owns a Compose project.** `COMPOSE_PROJECT_NAME` in `.env` (folder name plus a short path hash) scopes containers, networks, and volumes, so two stacks on one machine never collide. A stack written by a release before `0.3.0` hard-coded `facet-dev`; it adopts that name so its volumes are not orphaned.
- **The HTTPS port is checked before anything is written**, so a busy port cannot leave a half-built stack. A stack that owns its port is not probed — its own container holds it.

`--reset` deletes containers, volumes, and the database, then rebuilds. It never touches the doctype folder: that holds the user's YAML, not stack state.

The generated files:

| File | Content |
| ---- | ------- |
| `compose.yml` | GHCR images, `APP_ENV=dev`, `FACET_CONFIG_FILE=/app/config.dev.yml`, the dev config mounted |
| `config.dev.yml` | Only the loader-required sections plus dev values: `mail.adapter: dev`, `iam.secure_cookies: false`, `event.url` at the `redis` service, artifact store at `/data/store` |
| `.env` | `COMPOSE_PROJECT_NAME`, `FACET_VERSION`, `FACET_HOSTNAME`, `HTTPS_PORT`, and the generated `POSTGRES_PASSWORD` and `JWT_SIGNING_KEY` (P-256 PEM), mode 600 |
| `Caddyfile.prod` | The edge config |
| `facet.config.json` | `targets: { dev: { url } }`, `defaultTarget: dev` |
| `.facet-stack.json` | `projectName`, `seededAt` once the seed succeeded, `watchFolder` |
| `.gitignore` | `.env`, `.facet.local.json`, `.facet-stack.json`, build and OS ignores — the doctype folder stays tracked (its bundles are authored source) |
| `domains/` | The doctype folder (default on, `--no-watch` turns it off) |

The backend must boot as `APP_ENV=dev` because `facet seed:dev` refuses production (`src/iam/seed.cr`), and the known credential needs the dev seed. The mounted `config.dev.yml` sidesteps the shipped production example the entrypoint would otherwise render (`FACET_CONFIG_FILE` wins in `Config.resolve_config_path`). The template is self-contained (not a copy of the repo `config.dev.yml`), so it does not drift with the backend config schema; only the loader-required keys are emitted.

Steps: pre-flight `docker compose version` and the port probe, prompt hostname/port/doctype folder (skipped with `--yes`), write the files, `git init` when the folder is not already in a repo, `docker compose up -d --wait`, `docker compose run --rm backend db_reset --yes seed:dev` unless the marker says the stack seeded, then the key step. `--no-start` writes only; `--no-key` skips the key; `--force` pulls images and recreates containers; `--reset` runs `docker compose down -v` first.

**The key step mints through the backend, not the browser.** When `.facet.local.json` already holds a key for this instance, the CLI validates it with `GET /Api/iam/me` (Bearer key) and keeps it — `Kept the stored API key <prefix>.`. Otherwise it runs `docker compose run --rm -T backend keys:create admin@example.tld --role iam.Roles.admin --name facet-cli --json` (`Facet::IAM::KeysCLI`, the dev admin's role id comes from the same constant as the seed), parses the one JSON object, and writes it with `writeStoredKey`. No browser opens at any step; with `--yes` the whole run is prompt-free, and without a TTY the prompt guard (below) fails the run instead of hanging. `dev:key` runs the same mint for an existing stack (`--force` replaces a still-valid key, `--role` overrides the role).

`dev:status` reads the stack without side effects. `dev:stop` runs `docker compose stop` (`down` with `--remove`), never touching volumes.

## Connect and API keys

`connect` signs in and prints how to store a **user-owned API key**. The CLI signs in through the `facet-cli` OAuth app, so its session is app-scoped. The backend refuses app-scoped credentials on the self-service key routes (`POST /Api/iam/keys`, `GET /Api/iam/keys`, and `DELETE /Api/iam/keys/:key_id` answer `403`): a self-service key row has no `app_id`, so it would receive the full role instead of the app-grant intersection and escape the app's grant. `connect` therefore never calls `POST /Api/iam/keys` and never writes `.facet.local.json`.

After sign-in, `connect` prints the web UI page for the instance (`<instance>/Settings/api-keys`) and the command that stores the key: `facet-cli apikey --set -`. A folder with no `facet.config.json` also receives the `facet-cli init` hint, because `apikey` resolves its target from the config. The user creates the key in the web UI, then pipes or pastes it into `apikey --set`.

Flags:

| Flag | Effect |
| ---- | ------ |
| `--target <name>` | Named target from `facet.config.json` |
| `--url <url>` | Instance URL when the folder holds no `facet.config.json`. Together with `--target` → `ConfigError` |
| `--json` | Print one JSON result object instead of text lines |
| `--device` | Sign in with the device flow (see below) |
| `--no-wait` / `--resume` / `--timeout <s>` | Two-step device mode for agents (see below) |

With `--json` the command prints one object `{instance, account, role, api_keys_url, next}` — never a raw key; `apikey` stays the only command that prints a key. `next` is the storage command, prefixed with `facet-cli init &&` when the folder has no config.

**The prompt guard.** Every prompt in the CLI refuses to hang: when stdin is not a terminal, `prompt()` raises `PromptError` naming the question and the flag that answers it, and a pending question rejects when stdin closes. The error boundary in `src/index.ts` maps `PromptError` to exit code **2** — a usage error. The one exception is `init`'s documented piped-stdin path (three lines on stdin). `connect` asks only for the instance URL, when the folder has no `facet.config.json` and `--url` is absent: `facet-cli connect </dev/null` in such a folder exits 2 with the `--url` hint; no command exits 0 after an unanswered prompt.

The web UI and the backend CLI (`facet keys:create`) use the same `ApiKey.issue` service: key creation is refused with `422` when the role is not assigned to the account or its `connectivity` excludes the `api` channel.

Stored keys live in `.facet.local.json` at the project root, next to `facet.config.json` — **per folder, not global**, so several Facet setups can sit side by side. The file is gitignored and written mode 600. Shape:

```json
{ "apiKeys": { "https://facet.example.tld": { "key": "fct_…", "id": "…", "display_prefix": "fct_…", "role": "iam.Roles.editor" } } }
```

`id` is `null` when the stored key came from `apikey --set` and no list entry matched its prefix.

`apikey` prints the raw token for the resolved target on stdout and nothing else, so a shell can inline it: `curl -H "Authorization: Bearer $(facet-cli apikey)" …`. It fails (stderr, non-zero exit) when no key is stored or the stored key's `expires_at` has passed.

`apikey --set <key>` (or `--set -` to read the key from stdin, so it stays out of shell history) stores a key a human made in the web UI (Settings → API keys). The CLI validates it with `GET /Api/iam/me` before storing — an invalid key stores nothing and exits failing — fills `role` from the `/me` answer, and reads `id` and `display_prefix` from `GET /Api/iam/keys` by prefix match. It prints `Stored API key <prefix> (role <role>).` and never echoes the key.

`host` prints the resolved target's instance URL the same way — no trailing slash — so a request URL stays in one piece: `curl "$(facet-cli host)/Api/core/Domain/equipment" …`. It reads `facet.config.json` only and never contacts the instance; an unknown target raises `ConfigError`.

### Device sign-in and the two-step mode

`--device` (or `FACET_LOGIN_FLOW=device`) swaps the loopback callback for the RFC 8628 device grant: the CLI requests a device code, prints `To sign in, open: <verification_uri_complete>` on stderr, and polls the token endpoint — `authorization_pending` waits, `slow_down` widens the interval by 5 s, `access_denied` and `expired_token` fail with a clear message. The loopback flow stays the default; on a loopback timeout the error now hints at `connect --device`.

The CLI accepts `verification_uri` and `verification_uri_complete` only when they are HTTPS URLs on the instance origin. The browser launch calls the platform opener directly (`open`, `xdg-open`, or `rundll32` on Windows) and never passes a URL through a shell.

Agents cannot block for 10 minutes, and they must show the code to a human first, so the device flow splits:

- `connect --device --no-wait [--json]` runs the request step, prints the instructions (with `--json`: one object `{verification_uri, verification_uri_complete, user_code, expires_at}` on stdout), saves the pending state, and exits 0 at once.
- The pending state lives in `~/.config/facet/pending-device.json` (mode 600), keyed by instance URL: `{device_code, client_id, interval, expires_at}`.
- `connect --device --resume [--timeout <seconds>] [--json]` polls until approval, prints the sign-in result and key guidance, and deletes the pending state. The default `--timeout` is the time left before expiry.
- A `--resume` that runs out of time exits **3** (`Still waiting for approval. Run the same command again.`) and keeps the pending state — run the same command again to continue. A denied or expired flow exits 1 and deletes it. `--resume` with no pending state exits 1 with a hint to start again.

`login` carries the same `--device`, `--no-wait`, `--resume`, and `--timeout` flags.

Exit codes across the CLI: **0** success, **1** failure, **2** prompt refused (`PromptError` — non-interactive stdin), **3** still waiting (`DevicePendingError` — a timed-out `--resume`).

## Non-interactive init

`facet init` resolves its three answers in this order:

1. Flags: `--app <slug>`, `--build <dir>`, `--server <url>`. Any answer flag makes the run flag-driven: `--build` defaults to `dist`, and an omitted `--server` writes no target and skips the app check.
2. Piped stdin, when stdin is not a terminal and no answer flag is set: three lines, app slug, build folder, instance URL.
3. Interactive prompts, when stdin is a terminal.

`--yes` makes the run non-interactive: it skips the answer prompts and the "create app?" confirmation, and creates a missing app at once. Without `--yes`, a non-interactive run reports the missing app and leaves it uncreated. With no flags and no stdin answers the command throws `ConfigError`.

The piped-stdin path is the one prompt exemption in the CLI: a non-TTY stdin carrying lines still answers prompts. Everywhere else the prompt guard applies — a question with no answer behind it raises `PromptError` (exit 2) instead of hanging (see [Connect and API keys](#connect-and-api-keys)).

## Backend contract

| Call | Backend surface |
| ---- | ---- |
| Client registration lookup | `GET /OAuth/client-info?slug=…` (`OAuth::ClientInfo`, public route) |
| Token exchange + refresh | `POST /OAuth/token` (`grant_type: authorization_code` / `refresh_token`) |
| Device sign-in request | `POST /OAuth/device_authorization` (public; form `client_id`) |
| Device sign-in poll | `POST /OAuth/token` with `grant_type=urn:ietf:params:oauth:grant-type:device_code` (`authorization_pending` / `slow_down` / `access_denied` / `expired_token` / tokens) |
| Session validation | `GET /Api/iam/me` |
| Stored-key check / `apikey --set` validation | `GET /Api/iam/me` (Bearer key) |
| `apikey --set` id + prefix fill | `GET /Api/iam/keys` (bare array; match on `display_prefix`, `revoked_at` null) |
| Slug → app id | `GET /Api/app/App?filters[slug__eq]=…` |
| App read / create / rollback | `GET/POST /Api/app/App`, `PATCH /Api/app/App/:id` |
| Deployment list | `GET /Api/app/Deployment?filters[app_id__eq]=…&sort=-revision` |
| Deploy | `POST /Api/app/:id/deploy` (multipart; `$content` part + `files[<i>].file` parts; `activate` read from `$content`) |
| Discovery | `GET /Api/iam/apps/:slug/discovery` (`?role=`); `If-None-Match` → `304` means the stored file stays as it is |

The CLI never calls `POST /Api/iam/keys`: the app-scoped OAuth session cannot mint a user-owned key (see [Connect and API keys](#connect-and-api-keys)). API keys come from the web UI or, on a dev stack, from backend `facet keys:create`.

The deploy route answers `{id, revision, activated, files}` — not a document envelope. Reference filters carry the qualified form (`app.App.<id>`), and `active_deployment` is set to a qualified `app.Deployment.<id>` token.

## Testing

Vitest, `pnpm test` inside `packages/cli`. The module tests (`test/*.test.ts`) cover pure logic and HTTP mocks; the command tests (`test/commands/*.test.ts`) mock the `api`/`auth`/`login` modules and assert printed output; `test/program.test.ts` wires commander actions through the real argument parsing, including the exit-code error boundary. `test/keyfile.test.ts` covers the `.facet.local.json` store (round-trip, mode 600, per-instance keys, malformed input). `test/commands/connect.test.ts` and `test/commands/connect-device.test.ts` pin that `connect` never calls the API and never writes a key.
