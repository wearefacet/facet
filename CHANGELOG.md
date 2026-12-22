# Changelog

Notable changes to Facet. The project is pre-1.0: a release can contain breaking changes.

## Unreleased

### RBAC

- **App grants must cover every document level (breaking).** A parent-only grant no longer covers child read, list, create, update, delete, or named actions. App owners must add a grant at each child level or use a domain-wide grant. App discovery omits child doctypes that the app cannot reach. Sidecar host grants and `DocType` view exceptions are unchanged.
- **Document writes use one access order.** A class denial answers `403` for both an existing and a missing row. `PATCH` on a visible tombstone answers `410`; an invisible tombstone answers `404`. Multipart update checks access before it uploads files. Writes lock ancestors root-first and hold the locks through Lua hooks, parent recompute, event enqueue, and notifications.
- **A deleted document with empty content stays visible to its scope until the payload is pruned.** The delete trigger and every soft-delete sweep now stamp `meta.payload_pruned = false`, and the scope guard fails closed unless that marker is explicitly `false`. A tombstone whose original content was `{}` therefore still matches a content-based scope before the retention prune. A pruned tombstone, and a legacy empty tombstone written before this release (which carries no marker), stay fail-closed — the same non-disclosure as before.
- **Repeated `template_refs` collapse on write.** The role write path deduplicates repeated template references in first-occurrence order before the merge and stores the deduplicated list, so the role editor's Built-from strip (keyed by ref) no longer throws `each_key_duplicate`.
- **`$doc_id` and `$parent_id` scopes match qualified and bare ids.** A context set that selects a reference field returns the stored `{domain}.{Doctype}.{id}` form while `projections.id` is usually a bare ULID, so a `$doc_id` or `$parent_id` scope built from it matched nothing. Both tokens now bind the exact value plus the prefix-stripped bare id (using the scoped doctype for `$doc_id` and the child's parent doctype for `$parent_id`) across context sets, literals and `in` arrays: `eq` matches either form, and `ne` excludes both (`NOT (lhs = ANY(…))`) without widening. Qualified row ids (`core.DocType` rows, imported fixtures) keep matching their exact form, and an empty context set still fails closed.
- **Scoping reaches JSONB array fields and collection-reference fields.** A scope predicate on a stored JSONB array compiled through the scalar text extract, which serializes the whole array — `eq` against a context set matched nothing, and `ne` would have failed open. Array fields and collection references (`reference` with `collection: true`) now compile to JSONB containment: `eq`/`overlaps` to per-element any-membership tests, `contains` to all-of, with bare and qualified stored-form expansion for reference collections, and the null/empty-set fail-closed contracts preserved. The shipped list-path array `__overlaps` emitted `jsonb && jsonb`, an operator PostgreSQL does not provide on the supported versions; it now emits the same per-element tests. Context sets accept `eq`/`contains`/`overlaps` against array fields on their where side.
- **Scope equality on numeric fields binds as numeric.** `eq`/`ne`/`in` on integer and duration fields bind through `jsonb_as_numeric` with the same `::numeric` casts the user surface compiles, so a scope value of `100.0` matches the stored `100`, and the btree numeric index serves the RBAC path. A multi-value scope bound reads any-element on the RBAC path — the user surface reads all-of — and the parity suite pins the asymmetry.
- **"Rebuild from templates" confirms, then persists at once.** On a detached role the rebuild used to rewrite the editor draft with no confirm and linger as an unsaved change — the leave dialog silently discarded it on the first navigation. The click now opens the same danger confirm the detach flow uses (the custom rights, committed or unsaved, are replaced by the merged template rights) and saves `template_refs` immediately; the server re-merges and nothing unsaved remains.
- **The role page edits everything on one chaptered surface.** `/Configure/access/roles/{id}` renders Details, Grants, and Members as three chapter cards with a sticky rail on the right (`ChapterNav` with scroll-spy; below 900px the rail becomes a top strip). The role switcher is a Select in the page header — a switch still goes through the grants editor's `switchRole`, so both dirty confirms apply, and a denied confirm reverts the Select. The roles list is a row-per-role table (name, description, level, mode, member count) that opens the role page and hosts the new-role dialog, and a legacy `?role=` parameter plus the former `/details`, `/grants`, `/members` tab routes redirect to the named role. The new-role dialog's copy picker uses the shared Select primitive, and the Configure shell resolves the role id segment in breadcrumbs to the humanized label the page header shows. See [`doc/frontend/access-roles.md`](doc/frontend/access-roles.md).
- **Saving a composed role's details no longer detaches it.** The details save PATCHes only the power fields — `visible_tags` no longer travels, so the write cannot clear the composition. `unsavedEdits` becomes a multi-gate registry: the details form and the grants editor each hold a gate, and the leave dialog answers for any gate that holds edits.
- **The details form reads as cards, and the budget input takes a shorthand.** Three cards: General (a locked name, the `/ 100` level adornment, a description character count), Connectivity (one toggle card per channel), and the assistant token budget — which renders only while the assistant channel is selected, so deselecting the channel omits `assistant_token_budget` from the patch and the stored cap survives. The budget input accepts the exact integer or the compact `k`/`m`/`b` shorthand (`5m`, `16.7k` — case-insensitive, an optional one-decimal fraction); the arithmetic stays in integers until the final division, so `16.7k` parses to exactly 16,700, and a fraction that misses whole tokens is refused. The per-day hint abbreviates in the same notation and hides when the input does not parse (typing `50b` no longer renders `NaN`). While the form holds edits, a sticky bar carries the Unsaved-changes note and the Discard / Save buttons; the page header carries a badge with the committed level, and the seeded anonymous role renders a callout that names its contract — its read grants are the public API surface, and deleting the role turns unauthenticated access off. Specs cover the new budget mappings.

### Packages

- **Bundle identity drift and dangling app grants refuse at both doors.** A package doctype file renamed without a content update landed a row whose id and content disagree: the import keys the row on the file name, the content-keyed readers derive their view from the definition fields, and an installed app's grants then matched nothing even though the consent summary still named the targets. The import refuses `422` when a bundled definition's qualified name does not match its file name, and the archive validation demands the declared domain and doctype fields agree with the file name and every app grant target resolve — on the build door and the install door alike.
- **The installer's writes stamp `system:package`.** The domain-bundle and role-template writes rode the portable import machinery, which hard-codes `system:import`, so the audit trail could not distinguish an install from an import — only the `core.InstalledPackage` record carried the stamp. `Portable::Import.call` now takes an `actioner_id`, and the installer and upgrade pass `system:package` for their bundle and template phases; seed rows keep `system:import`, and the CLI, HTTP, and dev-watcher import routes are unchanged.
- **The mock marketplace's test package is now part of the sources.** The `equipment` package sources (1.0.0, plus the 1.1.0 upgrade fixture), the build scripts, and the test signing keypair moved from git-ignored `tmp/` scratch into the committed `pkgsrc/` directory, so a fresh clone can rebuild the dev registry: `sh pkgsrc/scripts/build_registry.sh` builds and signs the archives and the index into `tmp/registry`, and `./scripts/dev` runs that build on start when the index is missing. The test keypair is a dev fixture, not a secret — the public half is already inlined in `config.dev.yml`.
- **An uninstalled package leaves the Installed tab.** The `core.InstalledPackage` record is kept — it is the audit trail and the reinstall's starting row — but the marketplace lists it nowhere: the Installed and Updates tabs (the counts included) render live installs only, and an uninstalled package's browse card and detail page offer a fresh install again. Before the filter the row lingered with full affordances, and the only answer to a second Uninstall was the backend's `409`.
- **Deterministic package refusals answer at the door, not in the job.** An install whose template name a hand-authored `iam.RoleTemplate` row (or another package's template) holds now refuses `422` in the synchronous verify phase — the plan route, the install route, and the CLI's plan step — instead of answering `202` and failing the job. The same gate covers the upgrade plan for a template a release adds while a hand-authored row holds the name. An uninstall whose package domain carries an open branched draft now refuses `409` at the plan step and the enqueue route, with the same message `Domain::Drop` answers at execution time. Every job keeps its execution-time gates: state can change between enqueue and execution, and those late refusals still surface on the status route. The lineage decision lives in one shared predicate (`Import.template_lineage_refusal`), the draft predicate and message in `Domain::Drop`.

### IAM

- **The app launcher resolves the caller's role by its qualified id.** `GET /Api/iam/apps` resolved the active role's bare content name against `projections.id`, which stores the qualified `iam.Roles.admin` form — the bare name matched no row, and the launcher listed nothing for every caller. The role id is qualified at the call site, the same re-qualification the discovery route applies.
- **`facet keys:create` mints a user-owned API key from the shell.** The new backend subcommand resolves an account by email, resolves `--role` by id or bare name, and issues the key through the same service path as `POST /Api/iam/keys` (`ApiKey.issue`), so every 422 rule answers with the route's exact words: role not assigned to the account, `connectivity` without the `api` channel, bad name, non-future expiry. `--expires` accepts an ISO-8601 datetime or `Nd`; `--json` prints one `{id, key, display_prefix, role, expires_at}` object for scripts. The audit event stamps `Source=cli`, and events flush on dispatch like every CLI write. It is allowed in production on purpose: a person with a shell in the backend container already controls the database, and the checks plus the audit trail are the control. See [`doc/backend/cli.md`](doc/backend/cli.md) → `keys:create`.

### OAuth

- **Consent reports why no role is eligible.** When `usable_roles_for_app` rejected a role — missing required grant actions or an empty grant intersection — it dropped it with no log and no payload detail, and the route turned an empty role list into an `access_denied` redirect the user never saw. The consent screen now carries `ineligible_roles` (`role_id`, `reason` = `missing_required_actions` | `empty_scope`, and the exact missing labels from `GrantResolver.missing_required_actions`), the device lookup carries the same list, and one `Log.warn` per rejected role names the account, role, app slug, reason and missing actions. The consent screen's "No eligible role" branch lists each rejected role with its missing actions (or that it has no overlap with the app's grants), with English and French messages.
- **Consent routes accept a browser session only.** `GET`/`POST /OAuth/authorize` and the three `/OAuth/device/*` browser routes read the session themselves — they are public, so `AuthHandler` never runs its `typ`/`aud` filters on them. The helper accepted any token Facet signed, so a third-party app's `typ: "app"` token could approve a `facet-cli` device code — or an authorize request — as the user, electing any role they hold and escaping the app's own grant subset. It now accepts only a browser-session token (`typ: "access"`, no `aud`, never `app`/`preview`).
- **The device failed-code limit covers approve and deny.** Only the lookup route counted failed user codes, so a guessed code could bypass the throttle by hitting `POST /OAuth/device/approve` or `/deny` directly. All three browser-leg routes now share one per-IP and per-account budget (10 per 600 s) and answer the same `429 slow_down`.
- **The device authorization grant (RFC 8628) serves the CLI.** On a host with no browser, `facet-cli connect --device` requests a device code, the user opens `/OAuthDevice` on any device, types the 8-character user code, elects a role on the normal consent screen, and approves; the CLI polls `POST /OAuth/token` with the `urn:ietf:params:oauth:grant-type:device_code` grant and receives the same app session the loopback flow issues. The grant is allowlisted to `facet-cli` (`OAuth::Device.ALLOWED_SLUGS`, public clients only; a `resource` parameter answers `invalid_target`). `OAuth::DeviceStore` keeps the device code only as a SHA-256 digest, the user code draws from a 20-letter no-vowel alphabet, approve/deny/redeem are atomic and single-use, and the whole record dies after 10 minutes. The approval page shows the requester IP and user agent; approvals and denials land in the audit log as `device_authorization_approved` / `device_authorization_denied`; the session is revocable like any app session. Discovery advertises `device_authorization_endpoint` and the new grant URN. See [`doc/backend/oauth.md`](doc/backend/oauth.md) → Device authorization grant.

### CLI

- **`dev:install` checks the port again when the stored stack is not running.** A folder carrying `.facet-stack.json` skipped the port probe unconditionally, so a stopped stack with another process now holding the port sailed through to `docker compose up` (and an image pull) before failing. On a re-run the CLI now asks `docker compose ps --format json` whether this stack's `caddy` container is running and publishing the chosen port; only then is the probe skipped. Otherwise the TCP probe runs and the existing `Port N is already in use. Pick another with --port <1-65535>.` error fires before any write, pull, or start.
- **API commands honour the stored API key.** `currentToken` resolved `FACET_TOKEN` and the browser session, then threw "No stored session … Run login first", never reading the key that `dev-key` / `apikey --set` stores in `.facet.local.json`. The token order is now `FACET_TOKEN` → stored session → stored API key for the target instance, and the no-credentials message names both `login` and `connect`. A stored key carries the `apikey` source and cannot refresh: its 401 is final in both the request and discovery paths, like an env token. The project root threads from `loadContext` through `createApi` into `currentToken`; callers that omit it keep the old behavior.
- **`dev:install` no longer gitignores the doctype folder.** The watched folder holds authored bundles — definition YAML, Lua scripts, seed documents — which are source, not stack state. The generated `.gitignore` now hides secrets and local stack state only, and the `.gitkeep` written next to the bundles keeps the folder in a fresh clone. A re-run drops the stale `<folder>/` line from a `.gitignore` the CLI generated; a hand-written file is never touched.
- **A prompt with no terminal now fails instead of hanging (breaking).** Every CLI prompt runs a guard: when stdin is not a terminal and carries no piped answer, `prompt()` raises `PromptError` naming the question and the flag that answers it, and a pending question rejects when stdin closes. The error boundary maps it to exit code **2**. Before, `connect` with stdin at EOF could exit 0 after an unanswered prompt, with no key stored. `init`'s documented piped-stdin path (three lines) is unchanged.
- **`connect` no longer mints API keys (breaking).** Key minting from the CLI's OAuth session depended on `POST /Api/iam/keys`, which now refuses app-scoped credentials with `403` — a self-service key has no `app_id`, so it would escape the app grant. `connect` signs in and prints the web UI page for the instance (`<instance>/Settings/api-keys`) plus the `facet-cli apikey --set -` command; it never calls the API or writes `.facet.local.json`. The key-minting flags (`--role`, `--yes`, `--no-key`, `--name`) are removed. `--url <url>` names the instance when the folder holds no `facet.config.json`; `--json` prints one result object (`{instance, account, role, api_keys_url, next}`) — never a raw key. `apikey --set` stores the web-UI key, and its no-key and expired errors name the web UI page.
- **`connect` and `login` gain the device flow and a two-step mode for agents.** `--device` (or `FACET_LOGIN_FLOW=device`) signs in through the RFC 8628 device grant; `--no-wait` prints the sign-in URL and code and exits at once, saving pending state to `~/.config/facet/pending-device.json` (mode 600); `--resume` polls and finishes, keeping the pending state on a timeout — exit **3** with `Still waiting for approval. Run the same command again.` The loopback flow stays the default; its timeout hint now names `connect --device`. Exit codes across the CLI: 0 success, 1 failure, 2 prompt refused, 3 still waiting.
- **`dev:install` mints the dev key through the backend, not the browser.** The key step runs `docker compose run --rm -T backend keys:create admin@example.tld --role iam.Roles.admin --name facet-cli --json`, keeps a stored key that still validates against `GET /Api/iam/me`, and opens no browser. The new `dev:key` command runs the same mint on an existing stack (`--force` replaces a valid key, `--role` overrides the role); exit 1 when the folder holds no running dev stack. The browser connect path is gone from `dev:install`; the final hint names `facet-cli connect --device` for remote instances.
- **`apikey --set` stores a key made in the web UI.** `--set <key>` (or `--set -` to read the key from stdin, out of shell history) validates the key with `GET /Api/iam/me` before storing, fills `role` from the `/me` answer and `id` / `display_prefix` from the key list by prefix match, prints `Stored API key <prefix> (role <role>).`, and never echoes the key. A stored key from `--set` may carry `id: null` when no list entry matches.
- **`facet-cli version` prints the project version.** The build embeds the version from `shard.yml` at compile time — the same constant every portable bundle stamps as `facet_version` — and a guard spec fails the build if the constant degrades to the `unknown` fallback.
- **The entry guard resolves symlinks on both sides.** The guard compared a resolved `argv[1]` against a raw `import.meta.url`; under Node's `--preserve-symlinks-main` the two never matched and every command exited 0 with no output. Both sides resolve now, and the new entry tests spawn the built `dist` through a symlink and a foreign `argv[1]`.
- **`@facetapp/cli` is now 0.4.0.**

### Backend and operations

- **The replica breaker needs sustained lag to trip and reads both lag ceilings.** A single poll above the lag threshold no longer moves reads off the replica: the lag must stay above `replica_trip_lag_bytes` for `replica_trip_lag_sustained_ms` (default 1000 ms), while `replica_recover_lag_bytes` still gates recovery. Both `_lag_ms` keys are replaced by explicit byte keys (`replica_trip_lag_bytes`, `replica_recover_lag_bytes`); the old `_lag_ms` spellings still load as deprecated aliases at 1024 bytes per millisecond — setting both a byte key and its alias fails the config load.
- **The frontend release image runs on Bun.** The adapter-node output now runs under `oven/bun:1-slim` (`bun ./build/index.js`, non-root `bun` user, `bun -e` healthcheck) instead of Node. In the smoke stack the container uses about 48 MiB idle and 70 MiB after a 400-request burst, against 82 MiB and 205 MiB on Node. The build and production-dependency stages stay on Node + pnpm.
- **`GET /metrics` exports the control-plane series.** New series: HTTP latency histogram (`facet_http_request_duration_seconds`, by route, skipping `/Ws` and `/metrics`), assistant token counter (`facet_assistant_tokens_total`, by direction and estimate flag), active accounts per window (`facet_active_accounts{window}`, from a Redis sorted set touched by authenticated requests and throttled per account), live artifact count and bytes (`facet_artifacts`, `facet_artifact_bytes`, cached 300 s on the read-only pool), build identity (`facet_build_info{version,commit}`), the effective write-limiter settings (`facet_write_limit_rate`, `facet_write_limit_burst`, `facet_write_limit_replicas`, `facet_write_limit_max_concurrency`; `0` when the limiter is disabled), process start time and GC heap gauges (`facet_process_start_time_seconds`, `facet_gc_heap_bytes`, `facet_gc_heap_free_bytes`, `facet_gc_heap_max_bytes`), and collector failures (`facet_metrics_collect_errors_total{collector}`). Tenant-wide gauges read shared state with a lazy TTL cache and a 100 ms refresh bound; a failed refresh keeps the last value. `FACET_GIT_COMMIT` is a new Docker build arg. The metrics change needs no migration.
- **The dev watcher self-accepts the grant tickets its sync files.** The watcher imports every bundle as a system actor, so a filed cross-domain grant ticket stayed inactive — fail-closed everywhere, and nothing in the dev loop performed the acceptance — so a replicate field stayed empty until someone activated the grant by hand. In the dev loop the folder is the authority and the same developer authors both sides of the edge, so the sync cycle now flips every matching inactive ticket through the same write the activate route performs, queueing the mirror-row backfill in the same transaction. The pass is idempotent; the CLI, HTTP, and publish doors keep filing tickets inactive.
- **An unreachable PostgreSQL or Redis dies with a named fatal.** Both pools connect eagerly at boot, and a dead dependency died on an anonymous stack — `DB::ConnectionRefused` carries an empty message and the real reason sits in the cause chain. Server boot and every CLI command now answer a named, actionable fatal on stderr and exit 1: the service, the credential-free target from the config, the deepest cause-chain reason, and the remedy.
- **Domain index disposal finishes through `index:retry`.** A failed or interrupted deferred drop now keeps `doctype_indexes.disposal_pending = true`, and `facet index:retry` selects those rows, drops the physical index and statistics, and removes the tracking row. Deferred drops keep the configured `statement_timeout` instead of lifting it after commit. A definition re-created for the same key clears the flag and owns the index again. New migration `0021_index_disposal_pending.sql` adds the column.
- **A gated cross-domain hook warns once, loudly.** An event hook whose source domain differs from its owning domain fires only when an active `core.DomainGrant` admits the owning domain on the source doctype — fail-closed by design, but the refusal logged at debug level, so the hook consumed its stream entries with zero signal for the author. The gate now logs one WARN per hook, owning domain, and source domain, naming the grant to create; the warning re-arms when the hooks registry rebuilds (a grant dropped by a widening publish warns again), and production doors are unchanged.

### Workspace UI

- **Keyed `each` blocks no longer crash on duplicate keys.** A repeated key in stored or derived data threw `each_key_duplicate` and tore down the surrounding page. `ListView` drops repeated saved column keys at render time, `FilterBar` deduplicates `__in` values, and the role pickers (root layout, sidebar, RBAC editor, credentials panel, system settings) deduplicate role ids. The calendar legend, dropdown menus, package dialogs, role/template dialogs, and compare dialog key repeated entries by index; artifact reference keys use a null delimiter so concatenation cannot collide. The doctype editor refuses a field, action, argument, or child key rename onto a sibling key with an inline error, and the action/argument/child rows render by index so the input stays focused while typing.
- **Replicated fields never offer a write.** A replicated field is server-copied — every caller write answers `422` — yet the grid cell editor opened, the new-row draft carried a default, kanban lanes and relation toggles accepted moves, and the view editor offered the inline-edit checkbox. The shared field gate refuses them now, the columns form shows a `Replicated — read-only` note instead of the Edit checkbox, and the backend collection-view gate rejects `editable: true` on a replicated grid column and a replicated kanban `group_by`, with a message that names the replication.
- **The publish overwrite confirm shows the server's refusal text.** The conflict panel kept the backend `409` reason in state but rendered only the generic translated line; it now shows the server text verbatim, so the user sees the exact reason the publish refused.
- **The grid's floating editors leave the grid box.** The `longtext` textarea and the datetime-family frames (the datetime editor and the period pair) portal to the document body, as the enum list, the record menu, and the failure label already do. A short grid's scroll box cut them: with one row the editor could not flip upward — the room above the cell holds only the header — so the frame ended at the box's edge and the rest was unusable. The frame now covers its anchor cell, flips to growing upward from the cell's bottom when the viewport has no room below, and takes the cell's width when its content is narrow. The move keeps the focus and the selection the freshly mounted editor set, so a seeded draft does not lose the keystrokes that follow.
- **The reference field editor no longer shows a false On delete selector.** The selector had no change handler, and its options (`restrict`, `set null`, `cascade`) did not match the backend. Reference fields stay dangling on delete; cascade delete comes from `children` / `member_of`, not a reference. The backend applies `on_source_delete` (`keep` / `unset`) only to fields with a `replicate` config.

### Doctypes

- **Repeated collection-view column keys are refused.** `CollectionViewGate` now rejects a `config.columns` list with a repeated `key` (`422 duplicate_value`), on the table and grid surfaces, because the table and grid key their columns by `key` and a duplicate throws `each_key_duplicate` in the renderer.
- **A truncated `YYYY-MM` period or datetime value answers `422`, not `500`.** Crystal's ISO-8601 parser raises `IndexError` — not the format error the normalize path rescued — when it reads past the end of a short string like `2026-01`, so a truncated bound crashed the request before validation could answer. The three input-reachable sites rescue it now, and the value flows through the normal unparseable path: the standard `is not a valid ISO 8601` refusal.

### Assistant

- **Tool-call bars read as sentences, not raw traces.** `ToolCallBar` shows a per-tool icon, a human label derived from the resolved tool output (`tool-call-display.ts`), and a status pill; the technical tool name, arguments, and raw result stay in the disclosure body. Summary text comes from the Paraglide `assistant_tool_*` keys in `messages/en.json` and `messages/fr.json`.
- **`preview_view` accepts a stored view reference, and its schema is closed.** `kind='document'` now accepts `view_doc_id` (the `core.DocumentView` doc_id from `create_document_view` / `list_document_views`) as an alternative to re-sending the whole `template` tree; the chat card resolves the template through the data driver. The tool schema sets `additionalProperties: false`, and the callback rejects unknown keys and missing-argument calls with an error that lists the allowed keys (`kind`, `template`, `view_doc_id`, `surface`, `config`, `sample_data`, `title`). The domain-builder prompt and `iteration-workflow` skill teach the reference form.
- **Repeated list rows and preview columns no longer crash the chat.** `list_documents` rows collapse repeated `(domain, doctype, id)` identities in first-occurrence order, and `preview_view` drops malformed and repeated column keys (first occurrence wins), so the document list and preview table never throw `each_key_duplicate`.
- **Duplicate `show_documents` ids no longer crash the chat.** A model can repeat a document id in a `show_documents` call; the backend echoed the repeated ids in `rendered`, and the chat's id-keyed document list threw `each_key_duplicate` on live resolution or replay. The tool callback and the frontend parser now collapse repeated ids in first-occurrence order, so each document renders once.

### Fixed

- **A QA sweep closed a long tail of papercuts.** Highlights: event dispatch scopes to the reading subscriber's owning domain, so a hook fires once per source event instead of once per hook domain; a clean doctype draft round-trips its fingerprint, so it no longer reads as drift; `domain:import` prints one line on a malformed shard, not a backtrace; the JSON install path refuses the `into`/`roles` query parameters; publish warns when a `display_name`/`search` template changed and live rows exist; the RBAC editor re-baselines on the role identity; a removed `visible_tags` entry sends an explicit null; a money paste with no currency refuses; an abandoned picker search restores the stored reference; the error page keeps its restore subscription; `seed:admin` derives the account id the same shape `accounts:create` reports.

**Deployment notes for the Unreleased changes**

- **App owners must review child grants before upgrade.** Add the required action at each child doctype level, or use a domain-wide grant. A parent-only grant stops working for nested child operations. Also review clients that expected `404` on `PATCH` to a visible tombstone (`410` now) or on a missing row without a class grant (`403` now).
- **New migration `0021_index_disposal_pending.sql`.** It adds `doctype_indexes.disposal_pending` (default `false`). The container bootstrap applies it on the next start; a direct deployment runs `facet migrate`.
- No config change ships with these items. The device grant is enabled for `facet-cli` only; no other app can start it.
- The new `/metrics` series need no migration and no config change. Pass `FACET_GIT_COMMIT` as a Docker build arg to label `facet_build_info` with the commit; without it, the label is `unknown`.
- The CLI breaking change is behavioural: a prompt on a non-TTY stdin now fails with exit 2 instead of a silent exit 0. Scripts that relied on the silent path must pass the flags (`--yes`, `--no-key`, `--url`) or pipe answers.

## 0.2.7 — beta (2026-12-07)

Reusable rights and one-call app discovery. Role templates make a reusable set of rights a first-class document: roles compose from templates, a template update re-merges every referencing role, and the template's `source {package, version}` field prepares a richer import and export of capabilities — domains already move as bundles, the rights that govern them can move with them. An AI-built app reads the schema it needs from one discovery call, definition visibility for app credentials follows the grant surface, and the discovery payload walks the composition tree, so a generated app sees exactly what it can reach. The marketplace ships in the same release: an administrator installs a signed package in one action, and the domains, role templates, apps, and seed data move together. Domain export and import now stream past a million documents.

**Deployment notes**

- **New migration `0016_role_visible_tags.sql`.** It rewrites each role's `visible_tags` from a flat array to the per-doctype map (`{"*.*": [...]}`). The rewrite is idempotent — only array-shaped values are rewritten — and the container bootstrap applies it on the next start (a direct deployment runs `facet migrate`). The mutation log keeps the pre-migration array shape and the reader accepts both forms, so a rollback replay of a pre-migration mutation still loads.
- The embedded seed corpus changed: the new `iam.RoleTemplate` doctype and an evolved `iam.Roles` definition (the `template_refs` and `derived_from` fields). The `iam.Roles` definition carries a `schema_version` 2 bump with a `migrate_from_1` migration, so the next boot reconciles the definition through the normal schema-evolution gate — no action beyond the normal rebuild and restart. A role document still at the old version takes one lazy `migrated` snapshot on its first read after the restart; the rewrite is the same one migration `0016` already applied to the stored content.
- **New migration `0017_bulk_projection_columns.sql`.** It adds three nullable columns to `mutations` (`projection_display_name`, `projection_search`, `projection_links`). The create trigger prefers a non-null column value and falls back to the session GUCs; every existing writer keeps staging GUCs and stores NULL in the new columns, so its behavior is unchanged. Only the bulk document import fills the columns. The container bootstrap applies the migration on the next start (a direct deployment runs `facet migrate`).
- **Apps: definition visibility for app credentials now follows the grant surface.** An app token or an app-owned API key sees exactly the definitions its effective scope reaches. A deployed app that relied on the wider reach of a broad role must add explicit grants for the doctypes it renders from.
- **Apps: discovery payloads align with the enforced chain rule.** A doctype whose role lines do not cover every level of its composition path no longer appears in the payload, and a direct read of it answers the non-disclosing `404`. Enforcement already refused the rows; only the schema listing narrows.
- **New optional `packages:` section** for the marketplace. Keys: `registry_url` — the signed registry's base URL; empty (the default) keeps the marketplace off. `trusted_keys` — Ed25519 public keys in PEM form; a package signature must verify under one of them. `max_bytes` — the upload cap of one package archive, default `262144000` (250 MB). An instance without the section has no registry and trusts no extra keys.

### RBAC

- **`iam.RoleTemplate` is a new aggregate root.** Fields: `name` (unique, immutable), `label`, `description`, `permissions` (the role line shape), `visible_tags` (the same per-doctype map a role uses), and the optional `source {package, version}` provenance a package importer fills. A template carries no role powers (level, connectivity, budget) and is never assigned to an account.
- **A role is composed or custom, never both.** A composed role names templates in `template_refs`; the server merges their rights into `permissions` + `visible_tags` on every write, before authority runs, so every surface (UI, API, MCP, assistant) gets the same rule. Editing a composed role's rights turns it custom and records the provenance in `derived_from` (the refs and revisions it came from, the detach time and actor). The merge (`RBAC::TemplateMerge`) is ported to the frontend (`rbacModel.ts`), and both sides are specced against a shared fixture set.
- **A template update propagates.** The write re-merges every live referencing role in one transaction, and the normal fan-out eviction reaches active sessions and app tokens like any role edit.
- **Template writes stay inside the caller's authority.** `RBAC::RoleAuthority` judges a template write as the role writes it would produce: every line implied by a caller line, tags contained per entry, and a ceiling — the highest level among the composed roles that reference the template — that the caller may not exceed. A referenced template answers `409 template_in_use` on delete; the client resolves it by detaching the roles or removing the ref. `POST /Api/iam/RoleTemplate/:name/impact` previews the per-role effect of a proposed write (lines and tags added or removed, member count, whether the change widens a role).
- **Field visibility becomes a per-doctype map.** A role's `visible_tags` is now keyed by doctype path (`*.*`, `domain.*`, `domain.Doctype`); the effective set for a doctype is the union of every matching entry. The default stays fail-closed (`{"*.*": ["default"]}`), and the admin wildcard stays `{"*.*": ["*"]}`. See [`doc/backend/rbac.md`](doc/backend/rbac.md).
- **The access admin gains a templates page** (`/Configure/access/templates`): the template editor with its grants matrix, the impact preview before a used save, and a delete dialog that resolves the in-use case (detach the roles, or remove the ref). The roles editor shows a composed role's Built-from strip with template chips and origin dots, a detach flow with provenance, and a save-as-template path; the new-role dialog offers the composed start with a merged preview.

### Apps and discovery

- **`GET /Api/iam/apps/:slug/discovery` answers one app's whole data cross-section**: the effective permission manifest (grant ∩ role), the declared grants with their per-role activity, and the doctype definitions the effective scope reaches — fields masked to the role's visible tags, named actions cut to the granted ones. `App::DiscoveryCache` caches per (app, role) with fan-out eviction, a generation bump on doctype and domain changes, and ETag/304 revalidation. The SDK gains `facet.discovery(slug, { role? })` and the CLI gains `facet-cli discover`.
- **Definition visibility for app credentials now follows the grant surface.** An app token or an app-owned API key reading `core.DocType` / `core.Domain` used to answer from the user's role lines: an app holding a `read core.DocType` grant pinned to a broad role saw every definition in the installation. It now sees exactly the definitions its effective scope reaches — a grant on a doctype implies read on the definition it describes, and a `read core.DocType` grant entry is no longer needed. A deployed app that relied on the wider role reach must add explicit grants for the doctypes it renders from. See [`doc/backend/rbac.md`](doc/backend/rbac.md).
- **The discovery payload walks the composition tree.** A grant on a parent doctype also carries the schemas of its children and grandchildren — each present only when the role carries a line for the action at every level of that path, the same chain rule the document enforcer applies (a parent line alone never reaches a child). The rule also covers the doctype a nested grant names: a nested grant over a parent-only line now answers the non-disclosing 404 instead of listing a definition the app cannot read. An app can read and write child rows through the composition, so it now sees their schema.
- **Two discovery-cache races are closed.** Cache rebuilds run on the primary database, and an app or role eviction bumps the cache generation, so an in-flight build can no longer store a payload built from pre-eviction data as fresh until the staleness timeout. A discovery build that fails closed on malformed app or role content logs the reason at warn level instead of caching the refusal silently.

### Packages

- **The marketplace v1 ships.** A package is a versioned `.facet-pkg` archive (a zip) around unchanged v2 domain bundles. The manifest declares what the package provides and requires; a `CHECKSUMS` sheet carries the sha256 of every file; `facet package:build` validates and packs. `Facet::Package::Install` applies the whole package in one transaction: the domains (renamed per `--into`, with every cross-boundary reference rewritten), the role templates (stamped `source {package, version}`), the suggested roles, the apps (each with a fresh deployment), the seed rows, and one `core.InstalledPackage` record. `facet package:install` prints the plan, installs, and prints a summary; over HTTP the plan and install routes verify synchronously, then a `package_install` job applies the package. See [`doc/backend/packages.md`](doc/backend/packages.md).
- **Upgrade merges a new release onto the installed domains; uninstall tears them down.** Before an upgrade writes, it re-computes every stored surface fingerprint. A hand-edited surface is drift: the upgrade refuses `409`, or with `allow_partial` keeps the drifted surfaces and lands `partially_upgraded`. The plan previews the per-role impact of every changed template and reports the removed doctypes; it deletes nothing. Uninstall drops the domains, deletes the templates, and disables the apps. It recomposes each referencing role from its remaining template refs through the normal compose path; a role detaches only when the package held its last ref, and then carries no rights on the dropped domains. The record stays as `uninstalled` — the audit trail and the reinstall path. A reinstall re-attaches a role through an update whose `template_refs` is the ordered union — the package's refs first, then the role's current ones — so a ref an admin added outside the package survives the uninstall and the reinstall. The plan step and the enqueue route refuse `409` while a draft branched from a package domain is open, and refuse `409` when another live installed package holds rights on a domain this package provides — the refusal names the blocking packages and domains.
- **Install authorization matches what the install writes.** A request that ticks suggested roles needs create on `iam.Roles`, beside create on `core.Domain`, `iam.RoleTemplate`, and — when apps ship — `app.App`. The plan route, the install route, and the job's execution-time gate hold it; upgrade has no roles payload. The catalog and readme routes need create on `core.Domain` only — the same key the `/Configure/packages` page demands — so opening the marketplace never walks into a `403` the browse surface alone raises.
- **Spooled package files die with the refusal.** The upload routes delete the temp archive on every refusal — both `413` paths, the not-a-zip and unreadable-package answers — and on a mid-spool exception. The install and upgrade jobs delete the downloaded package in an `ensure`. `Registry.fetch_package` deletes its spooled archive when the file write or the signature check raises.
- **The archive reader hardens its bounds, and dotfiles ship.** Zip extraction refuses when the unpacked bytes pass `packages.max_bytes` × 10 — counted from the bytes written, not the zip's declared sizes, so a zip bomb hits the cap mid-stream. Every registry download streams with the same cap and always closes the client. Dotfiles (for example `dist/.well-known/…`) now land in `CHECKSUMS`, in the built zip, and in the app's dist read — the files ship, and their checksums verify.
- **The registry is a static, signed surface.** `index.json` carries the catalog metadata and its own detached signature; the instance fetches it on demand, verifies it, and never caches it. Packages carry detached Ed25519 signatures (`facet package:sign` writes `<archive>.sig`). Every HTTP route verifies the signature before the archive parses; a registry download also verifies the index sha256. A signature must verify under one trusted key — with none configured, every verification fails.
- **The admin surface is `/Configure/packages`**: the Browse, Installed, and Updates tabs; the package detail page (README, version list, license, plan dry-run); and the install, upgrade, and uninstall dialogs with plan review and live job status. With no registry configured, the catalog tabs hide and the installed list stays, so upgrade and uninstall keep working.

### Portable domains

- **Domain export and import scale past a million rows.** `facet domain:export --with-documents` streams every document into JSONL shards (`documents/{qualified}/NNNNN.jsonl`, 10,000 lines per shard, ordered by id) under one `REPEATABLE READ, READ ONLY` snapshot, with keyset reads per doctype — the CLI's memory stays flat at any row count. The zip writer refuses past the format's 65,535-entry and 4 GiB caps before it writes a byte (the error names `tar.gz`); the reader reads the documents section in place through the zip central directory. The shard layout is additive: `format_version` stays `2`, the per-file YAML layout stays readable, and a doctype directory that mixes both kinds is refused. See [`doc/backend/portable-domains.md`](doc/backend/portable-domains.md).
- **The import into a fresh target runs in two bulk phases.** Phase A applies the definitions and validates every row in one all-or-nothing transaction (in-bundle duplicates per unique field included). Phase B commits rows in chunks (default 5,000) through one set-based `INSERT ... SELECT FROM unnest` per chunk; migration `0017` carries the projection values per row, so the trigger stays the only projection writer. A failed chunk leaves the committed rows standing: `--resume` skips the committed ids and converges to the clean-run end state, and `--drop-on-failure` drops the domain (the mutation residue stays — a drop is not a rollback). Merge imports keep the single-transaction path, capped at `import_export.max_import_rows`. The post-commit `display_name` / `search` backfill scans in keyset batches. `scripts/bench-portable-documents.cr` measured 3,445–3,869 rows/s and 86 MB peak RSS at one million rows.
- **A failed chunk names the row and commits nothing extra.** When a chunk write fails, the probe replays the chunk one row at a time inside one transaction that always rolls back — a savepoint per row, and the first failing row names the failure. The earlier probe ran each row in its own transaction and left the rows before the failing one committed; a transient failure committed every row it replayed. `written: 0` and the `stopped after N committed documents` message are now truthful, and `--resume` is unchanged. The import route also deletes its spooled upload on both `413` paths.

### Doctypes

- **The reproject rewrites the derived columns directly, with no audit-log mutations.** A re-projection is projection maintenance, not a document change: the run updates `search`, `links`, and `display_name` on every live row with one guarded `UPDATE` per row — no `mutations` row, no event, no GUC staging. The audit log no longer grows by one row per document, and `last_updated_by` keeps naming the last real writer. The values come from the same compute pipeline a write stages, so the two appliers cannot drift; the `state` guard in the UPDATE is the concurrency control — a concurrent write wins, and the run counts the row as superseded. A run aborts when the definition changes under it (the run pins the definition state at start and re-checks it once per page), and a newer enqueue cancels a live run through a Redis cancel key instead of answering `409`. The run's whole audit footprint is one snapshot mutation on the `core.DocType` definition row. See [`doc/backend/doctype-system.md`](doc/backend/doctype-system.md) → Doctype::Reproject.

### Index management

- **A failed index build is retryable from the platform.** `POST /Api/Indexes/:id/retry` claims an `error` row — or a `pending` row stale past 10 minutes — with one conditional UPDATE, re-checks the doctype definition, and rebuilds or removes the index in a background fiber under the DDL gate. The response never blocks on the DDL: it answers `202` with the claimed row, `404` for an unknown id, and `409` for a row it may not claim. The platform Indexes page gains an Actions column with a Retry button. See [`doc/backend/index-management.md`](doc/backend/index-management.md).
- **Managed DDL lifts the session statement timeout for its unit.** A `CREATE INDEX CONCURRENTLY` can wait for long concurrent transactions in its snapshot-wait phase; the interactive budget killed such a build mid-flight (57014). `exec_ddl_with_deadlock_retry` lifts the timeout to `0` for the unit and restores it after. Inside a caller's transaction the lift is skipped — the caller's budget governs.
- **Inline DDL holds the DDL gate across its transaction.** The teardown paths drop indexes with plain `DROP INDEX` inside a caller transaction: the dev domain watcher's sync cycle, the publish and drop routes, and `Package::Uninstall.call`. A `CREATE INDEX CONCURRENTLY` fiber mid-build waits for exactly those transactions, so the overlap was a `40P01` deadlock that PG resolved by killing the DROP — every teardown unit then failed in turn, and the dev loop repeated the storm on the next save. `Index::Manager.with_ddl_gate_session` is the wrapper these transaction openers use: it takes the session gate before the transaction opens and releases it after; a nested opener re-acquires cheaply.

### Assistant

- **Recent conversations on the welcome page.** The welcome screen lists the surface's last five unarchived conversations, newest first — one click back into a chat. The section scopes to the surface's context (workspace chats in the workspace assistant, builder chats in the builder), shares the rail's row-label rules, and takes the same selection path as a rail row. An empty or failed fetch renders nothing, so the welcome stays clean.
- **The docked assistant keeps its open conversation across a shell change.** The live routes host the docked column in `AppShell` while Configure mounts its own column, so every live ↔ Configure round trip remounted the panel and reset it to the welcome screen — the floating window never had the problem (one persistent mount). The panel now records the open conversation per surface context in module-level session memory and re-opens it on mount through the normal selection path. `+ New` forgets the entry — an intentional welcome survives a remount. The memory dies with the page, so a reload still starts on the welcome.

### Documentation

- The site teaches the discovery flow to agent readers: the endpoint's child walk, the per-level chain rule, and the packages SDK and CLI pages.

## 0.2.6 — beta (2026-12-05)

High-availability deployment and monitoring. Reads route to a PostgreSQL read replica with LSN-based read-after-write consistency, and a circuit breaker falls back to a read-only primary pool when the replica is lost. Event streams are bounded by time, held at the slowest consumer group, and stale consumer groups are reclaimed. A per-instance write limiter, structured JSON logs, and streamed artifact I/O prepare a multi-pod deployment. RBAC now requires a line on every level of a document path, and the domain editors gain a Hooks tab. Notification emails ship next to the in-app bell, and the workspace assistant docks as a shell column, greets with a welcome screen, and stops guessing the filter grammar.

**Deployment notes**

- No new migration file. No schema or default change. Every new key below has a safe default: the read replica is inert without a `replica:` entry, and the write limiter is off until a rate is set.
- **`logs.format` now defaults to `json`.** A deployment that parsed the old plain-text lines must read JSON, or set `logs.format: text`. `logs.stream` (`stdout` or `stderr`) is new. The process does not read a service name from config: the Helm chart sets `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES` per customer.
- **RBAC: a document child now needs a line on every level of its parent chain.** A role that held only `read domain.Child` (matched by prefix) no longer reads the child; it needs `read domain.Parent` and `read domain.Child`. A bare-domain line (`"on": "domain"`) and a wildcard line cover every level. A deployed role that relied on the old prefix match must add the parent line. See [`doc/backend/rbac.md`](doc/backend/rbac.md).
- **New optional `database:` keys** for the read replica and its breaker: `replica_poll_interval_ms`, `replica_max_wait_ms`, `replica_stale_after_ms`, `replica_trip_poll_interval_ms`, `replica_trip_after`, `replica_recover_after`, `replica_trip_lag_ms` (validated, not read), and `replica_recover_lag_ms`. A `replica:` that can be lost should open lazily (`initial_pool_size: 0`) with a short `checkout_timeout_s`.
- **New optional `event.retention_seconds`** (default 600, `0` disables) and `event.trim_cron`. Streams are now trimmed by time, not only by `maxlen`. `event.group_reconcile_cron` (hourly) drives the stale consumer-group reclaim.
- **New optional `write_limiter:` section**, disabled by default (every limit `0`). Keys: `rate`, `burst`, `bulk_rate`, `bulk_burst`, `max_concurrency`, `max_wait_ms`, `replicas`; they may use `!env` links to `FACET_WRITE_*`.
- **New optional `memory.max_heap_mb`** (default `0`, unbounded). The container entrypoint exports it as `GC_MAXIMUM_HEAP_SIZE` before the server starts. Set it below `resources.limits.memory` on a pod.
- **New migration `0015_notification_email.sql`** adds the two email-state columns to `notifications` and backfills every pre-existing row to `skipped`, so the first digest after the upgrade never mails the unread history. **New optional `notifications.email.*` keys**: `enabled` (default `true`), `digest_cron` (default `"0 * * * *"`), `digest_min_age_s` (120), `digest_max_items` (20), `instant_delay_s` (60), `max_age_hours` (24). With `enabled: false`, no notification email is queued and the sweep marks pending rows skipped — the air-gapped / no-SMTP posture.

### Read replica

- **Reads route to a replica with LSN-based read-after-write consistency.** Active only when a cluster entry's `replica:` URL differs from its `url`; config-only and off by default. The commit WAL position is captured after `COMMIT`, write responses carry `X-Facet-LSN`, and flushed events carry `lsn`. A read with `X-Facet-Min-LSN` waits for the replica to catch up or falls back to the primary. Server-side consumers (hooks, replication) pin the primary, webhook deliveries carry `X-Facet-LSN` (header only), and the SDK and the web app each keep the highest LSN they have seen and echo it on every request. Routing counts on `facet_db_read_route_total`.
- **A circuit breaker falls back to the primary.** `ReplicaWatermark` trips after `replica_trip_after` failed polls in a row, or at once when the lag exceeds `replica_recover_lag_ms`; it recovers after `replica_recover_after` healthy polls under that ceiling. While tripped, reads go to a lazily opened read-only fallback pool at the primary URL, so a lost replica degrades to a one-instance setup. A failed replica checkout trips it too and retries on the primary. A read that asked for the replica still cannot write.
- **The replica pool is hardened for a dead node.** It opens no connection up front and sets kernel `TCP_USER_TIMEOUT` on every replica connection, so a node that drops packets cannot hang a connect. Idle connections drain on a trip.
- **`facet_db_replica_healthy` and `facet_db_replica_lag_bytes` emit as scrape-time gauges**, labelled by entry name; a promoted primary reports zero lag. `GET /Healthcheck` gains a `replica` section with the per-entry breaker state.

### Events and operations

- **Event streams are bounded by time.** `Cron::EventTrim` trims every stream key to `now - event.retention_seconds` once a minute (exact `MINID` form), so steady state is rate × retention entries; `maxlen` stays as the burst cap.
- **The trim is held at the slowest consumer group.** The floor is `min(now - retention, lowest last-delivered-id across all groups)`, so a group behind the window never loses an unread entry; the pass logs a structured warn only while a group pins the stream with unread entries (`lag > 0`) or while the lag is unknown — a caught-up group on a quiet stream stays silent.
- **Stale consumer groups are reclaimed.** `Cron::EventGroupReconcile` (hourly, `event.group_reconcile_cron`) destroys groups whose owning subscription is gone: a deleted domain's `cg:repl:` / `cg:hooks:` groups, the groups of a removed grant or hook, and a bare group whose domain is not published. Fixed subsystem names (`cg:sidecar:*`, `cg:webhooks:*`) and unknown `cg:*` shapes are never destroyed. New replication consumer groups start at `0` and replay the retained stream (the handler converges); hooks and webhooks keep `$` so a replay cannot re-fire automations.
- **`Cron::EventLagCheck` warns on two bounds**: count (`lag_warn_entries`) and age (a group's last-delivered-id older than 80% of the retention window).
- **A per-instance write limiter is available, disabled by default.** A GCRA rate limiter per request class (interactive, bulk) plus an optional concurrency cap on read-write transactions. The entry fee is paid at the read-write checkout and the real cost is settled at commit; system work (migrations, compaction, retention, cron) is never throttled. A throttled write answers `429` with `Retry-After`; the SDK retries idempotent requests and surfaces `WriteThrottledError` on mutating calls. Series emit under `facet_write_*`.
- **Logs are structured JSON aligned with OpenTelemetry.** Each line carries service and resource attributes, the active trace and span ids, the request domain, structured emit data, and a bounded exception backtrace. The request log moves to a first-party handler.
- **Registry rebuilds and per-item chatter move to DEBUG.** Registry rebuild lines (grants, replication, hooks, webhook) and per-item or per-tick lines (hook and webhook skips, enqueue, schedule fire, cron fire, subscriber channel change) are DEBUG now; INFO stays for state changes and pass lines.
- **Import and export no longer retain per-row spans.** `Facet::Telemetry.suppress` runs the import row loop, the export row stream, and the post-commit event flush on one detached span, so a large import no longer holds a `db.statement` per row and the end-of-run `to_protobuf` burst is gone. A facet-owned Redis integration replaces the shard's, so Redis commands can be suppressed.
- **Artifact upload and download stream.** The SHA-256 streams the spooled file, the S3 `PUT` streams with `Content-Length`, a download spools to an unlinked temp file, and the serve path copies from the S3 body with a server-side `Range`.

### Index management

- **A deadlock retry inside a transaction runs each attempt in a savepoint.** The inline index-disposal path (`concurrent: false`) runs its DDL in the caller's transaction. A failed statement aborts that transaction, so every later statement on the connection failed with `25P02` ("current transaction is aborted") — the disposal loop turned one real failure into a cascade and left the remaining indexes behind, and the deadlock retry's next attempt answered `25P02` instead of retrying. Disposal units and each retry attempt now run in a savepoint when a transaction is open, so a failure rolls back to it and the caller's transaction stays usable. See [`doc/backend/index-management.md`](doc/backend/index-management.md).

### RBAC

- **A document child needs a line on every level of the parent chain.** A child doctype is always reached through its parent; the enforcer no longer matches the composition path by prefix, so `read crm.Opportunity` no longer grants `read crm.OpportunityTask`. Read requires the line on each level, with each level's scope evaluated against that level's row. The flat child route narrows rows by a `parent_id` `EXISTS` chain, and a child write requires the parent chain to be readable. Sidecars keep the host-derived prefix rule; `CollectionView` / `DocumentView` and `core.DocType` / `core.Domain` keep their metadata-gate exceptions.
- **A bare-domain line covers every level of a document path.** A domain-wide role (`"on": "domain"`, no path) matches every level, the same prefix semantics a bare-domain line already had.

### Authentication

- **The login page discards a live session.** An unauthenticated browser bounced to `/Login?redirectTo=…` with a live cookie skipped MFA and broke a fresh PKCE flow. The page now ends a live session through `POST /Api/iam/logout` before the credentials form renders.

### Security

- **The email templates escape interpolated values.** The invite and password-reset `html.ecr` templates interpolated `@display_name` and the link raw; a display name containing HTML was an injection vector in the recipient's mail client. Every interpolated field in the existing and new notification templates now goes through `HTML.escape`.

### Configure and builder

- **The domain editors gain a Hooks tab.** Between Doctypes and Editors, in both the builder draft and the published domain, a rail lists the domain's hooks and the editor pane edits the selected hook's trigger (a foreign-domain event source with its event list, or a cron schedule) above a Lua script pane. Client-side checks flag a missing `on_event` / `on_schedule` export and a malformed cron expression. An empty event list is sent as omitted (match all).
- **The currency catalogue is a grid.** The Configure currencies listing renders as a grid ordered by name, leading with name, symbol, ticker, active, and favorite. The currency entry leaves the sidebar and command palette and becomes a Currencies chapter on the system settings page, with the breadcrumb Configure / Platform / Settings / Currencies; the route and its section guard stay in place.
- **A tab-less listing persists its grid sort.** A header click on a tab-less grid writes the sort to `localStorage` under the `default` key, so the order survives a reload; before, the sort handler dropped every click.

### Assistant

- **The workspace assistant docks as a shell column.** A Dock action moves the window into a full-height column of the `AppShell` grid, between the rail and the main content; the dock state, the column width, and the conversation-rail collapse persist under `facet.assistant.*`. While docked, the host builds the shell around the column, so the page keeps one shell and the docked grid keeps the rail's floating menus above it. The Configure shell docks the same assistant in its own grid, with the same dock and position state as the workspace window.
- **The chat empty state greets with a welcome screen.** Example prompts sit where the blank conversation was; picking one fills the composer and places focus in it, so typing goes to the text immediately.
- **The assistant's tool calls stop guessing the filter grammar.** `Audit::List` accepted a non-string filter value (a nested object) and compiled it to no clause, returning the unfiltered log while the caller believed it had filtered — it now answers `422` (`invalid_filter_value`), naming the flat-key form. `list_doctypes` returns the bare doctype plus domain instead of the qualified `domain.Doctype` id, so a caller passing it back no longer doubles the prefix (`crm.crm.Deal`). The three system prompts mandate `read_skill` before filters, aggregates, longtext writes, and relation work.

### Workspace UI

- **Calendar and kanban live-refresh on document mutations.** The table and grid reload on a collection WebSocket event, but calendar and kanban build their own data source, so the refresh signal never reached them and mutated rows stayed stale until a manual month navigation or reload. Both surfaces now track the signal and refetch with the rest.
- **The Referenced by panel drops sidecar and child referrers.** Comments (attached sidecar records) and owned children (member_of composition) are not cross-references between independent documents, and each has its own surface; the panel requests `references_only` and the backend skips their doctypes. The opt-in filter leaves the delete-confirmation warning and the MCP `get_backrefs` tool on the full list — the warning counts dangling links, and the tool stays the inverse of `get_links`.
- **Fullscreen overlays peel off the assistant, and Escape peels them one per press.** The fullscreen shell (image lightbox, Markdown / CodeEditor expand) painted under the floating assistant when opened from a surface that creates a stacking context (the show page's sticky sidecar rail, the peek drawer's body). The shell portals to `document.body`, so its tiers compare at the root, and layered overlays close one per Escape press (lightbox first, expanded panel second).
- **Calendar views highlight today and mute past days.**
- **A reference capsule in a kanban card opens its document.** The card surfaces wired no click handler, so the capsule fell back to a non-interactive span.
- **The peek drawer's actor line resolves the account label.** A machine principal that had resolved a label earlier no longer paints it over an account-created row; a machine principal always renders the localized System label.
- **The document history rail renders in full.** The end caps matched every row (each row button is its own `<li>`'s only child), so each rail collapsed to an 18px stub; the caps now read the `<li>` position and the rail hides for a single-row history.
- **The floating assistant window takes the lowest floating tier.** The window drops from `z-index: 90` to `6`: a QuickView peek drawer, an in-surface popup, or a fullscreen expand opened over it now paints above it, and a modal backdrop still dims it. The collection view editor leaves its private `1000/1001` tier and joins the standard dialog tier (`100/101`). The tier map lives in [`doc/frontend/workflow.md`](doc/frontend/workflow.md) → Overlay z-tiers.
- **The empty comment surface takes clicks below the first line.** The composer reserves a tall editor box while an empty comment is one line tall, and the chain below the sizing wrapper collapsed to that line — a click on the empty area never placed the caret. Every level down to the ProseMirror element flex-fills the box.

### Notifications

- **Notification emails ship.** A new per-account `notifications.email` preference (`digest` | `instant` | `off`, default `digest`) adds an email channel next to the in-app bell. `digest` batches the unread backlog into one hourly email; `instant` sends one email per notification after a grace delay (`instant_delay_s`, default 60s) unless the recipient reads it in-app first; `off` sends nothing. Delivery is at-most-once — a lost email is accepted, and the hourly sweep reconciles what a dead job left behind. The Settings → Notifications chapter gains the three-option control. See [`doc/backend/notifications.md`](doc/backend/notifications.md) → Email channel.

### Documentation

- The read-replica guide lands on the site (EN + FR), with the config keys, the health gauges, and the `X-Facet-LSN` / `X-Facet-Min-LSN` contract.
- The RBAC pages describe the per-level parent-chain rule and the bare-domain scope, across the engineering docs and the site.
- The one-pod-per-tenant Kubernetes shape and the heap cap are documented in `doc/ops/kubernetes.md`.

### Packages

- **`@facetapp/sdk` — the LSN watermark is now per client.** The module-global `observeLsn` / `currentMinLsn` helpers are replaced by an `LsnTracker` class, and `requestJson` tracks a position only when a tracker is passed in `RequestOptions.lsn`. `createFacetClient` wires one tracker per client, so a server-side SDK serving several users no longer shares a read-after-write watermark. A custom pipeline that called the old helpers must create its own `LsnTracker`.

## 0.2.5 — beta (2026-12-01)

Backrefs move to their own table, notifications name the app that produced them, and the app assistant's embed package becomes a browser-ready bundle. Onboarding gets an invite cooldown, the builder lands on the domain it published, and a cron fire now leaves a log line. This section also carries the 2026-11-30 QA sweep and the follow-up fixes it turned up: mentions notify from every longtext field, every listing carries a bulk-action bar, projection rows name the account that created and last wrote them, and a replication backfill repairs a lost event. The WebSocket stays alive through an idle proxy and no longer raises a false refresh chip.

**Deployment notes**

- **Migration `0012_projection_audit_actors.sql` adds two columns to `projections`.** `created_by` and `last_updated_by` are nullable `text` columns that mirror `mutations.actioner_id`; the migration backfills them from the mutation log, indexes them, and redefines the projection triggers so every write stamps them. `NULL` means system (a seed, a machine principal, or a row whose history was compacted). The `-- DOWN` section restores the `0001` trigger bodies before it drops the columns. Run `facet migrate` as usual.

### Links and backrefs

- **Backrefs come from a `document_links` table.** The old GIN plan walked a whole doctype's primary key when it held no referrer; the table leads with `target`, so a backref lookup touches only the rows that reference it. `Document::Backrefs` keeps its contract — it now queries only the doctypes that reference the target, intersected with the caller's readable doctypes.

### Notifications

- **A notification names the app that produced it.** A row carries `app_id` (`NULL` for Facet). A list filters by `?app=<id>`, every row payload includes `app_id`, and the panel shows an app chip on app rows. A mention stages `data.origin` (`{app_id, app_name}`) for the chip label.

### Apps and onboarding

- **`@facetapp/chat` ships as one browser-ready bundle.** `dist/index.js` now bundles every runtime dependency, Svelte included, so a plain JavaScript project loads it with no Svelte plugin. `mermaid` stays an optional lazy import with the plain-code fallback. The embed docs state the build requirement and that the stream route ignores a per-turn `language` field (the language is baked at conversation create).
- **An invite has a cooldown.** `send_invite` refuses a resend inside `iam.invite_cooldown_seconds` with `429` before the token rotates, so a double submit cannot email twice or kill a live link. `credential-states` carries `resend_available_at` for the countdown.
- **A created `iam.Account` lands on its show page.** The credential panel moves to the top of the show page and a successful invite shows a toast.
- **The document-view template gains an `action` node.** A button runs one named doctype action on the current document, gated on `can()` and the action's `states` gate, with an args prompt and an `onactiondone` refresh hook. The validator rejects an undeclared action.
- **Activating a grant queues the replication backfill.** A consumer document created while a grant was inactive kept a null replica; activation now enqueues one `replication_backfill` job per consumer doctype that has a replicate field pointing at the producer (see `jobs.auto_backfill_on_grant`).

### Configure and builder

- **A published domain row names a link to the live domain.** A plain click navigates client-side; a modified or middle click opens a new tab.
- **The per-domain draft and export row menu is gone.** "New draft" and "Export bundle" are removed from the row menu; a draft is created only with "New domain", which moves to the Published group header. The unused client export helpers are dropped.
- **A plain publish lands on the published domain.** A publish with no grant tickets used to stay on the dead draft route; it now navigates to the live domain. A publish with tickets keeps the report dialog.

### Workspace UI

- **Readonly longtext images open a full-size lightbox.** A click opens the image in a fixed overlay; Escape, a scrim click, or the close button dismisses it. Edit-mode clicks keep the caret.
- **A typed hex in the color field is saved.** `ColorInput` fires `onchange` on a successful typed parse, so the form stores the typed value instead of the old one.
- **A saved document leaves the form clean.** The unsaved-edits guard no longer reports "Unsaved changes" on the first navigation after a create, nor arms `beforeunload` on a reload. The dirty baseline re-seeds when the edited document changes identity, stored content is coerced field by field so it compares like the form bag, and an unset boolean no longer seeds a `false` that marks a freshly opened edit form dirty.
- **A create waits for an in-flight file upload.** A save clicked while a file field was still uploading built the document without the file, and the late artifact-id write then re-dirtied the saved form and armed the leave guard. The uploader now registers its upload with the form's field-stage gate (the same gate the secret input uses), so the create includes the file and the form stays clean.
- **A confirmed overwrite publish re-sends against the draft.** The publish dialog froze the draft it opened on, and the second submit (the one that carries `overwrite: true` after the 409 confirmation) now names that draft. Before, the host's builder store had already reset its draft id when the first publish landed and dropped the draft, so the confirmed re-send failed as "no active draft" and left the dialog open on a bare error.
- **A count of one reads singular in the grid.** The new-rows chip and the read-only paste toast take a singular and a plural form (`1 new row`, `1 read-only cell skipped`) in both locales.
- **A system principal renders as a plain actor label.** The `created_by` / `last_updated_by` columns show the localized System label for a machine principal instead of a broken `iam.Account` reference.
- **The peek drawer names the account that created the document.** The drawer's `Created by` / `Last updated by` line resolves a bare account id to its `iam.Account` label instead of showing System. A machine principal still renders the localized System label.

### Backend and operations

- **Static `fct_` API keys are accepted on the WebSocket subprotocol.** A browser cannot set `Authorization` on a WebSocket upgrade, so the `Sec-WebSocket-Protocol` list now takes an `fct_` key beside an app JWT; the api-connectivity gate still bounds the key to a service identity.
- **A successful cron fire logs one INFO line and counts a run.** The scheduler logs `Cron task <id> fired (tick <unix>): <duration>ms` and increments `facet_cron_task_runs_total`; the failure line gains the duration.
- **Agent tool descriptions state which tools take no arguments.** `list_domains`, `whoami`, and `ping` now say so.
- **A debounced mermaid refresh applies its new source.** `mermaid-fence.ts` called the Svelte 5 `$set`, which no longer exists, so a diagram whose fence changed threw an unhandled `component_api_changed` error. The new source now goes through `flushSync`.
- **A read-only cell paste reports a singular skip.** The read-only paste toast says `1 read-only cell skipped` for one cell and the plural form above one.

## 0.2.4 — beta (2026-11-30)

The 2026-11-24 QA sweep: sixteen confirmed findings closed, plus the follow-up fixes the review and a full end-to-end run against a real stack turned up.

**Deployment notes**

- No new migration file. No schema, default, or environment-variable change.
- **Document-view templates are validated at every write door.** A template that names an unknown node type, an unknown `relation.source.rel`, or a duplicate relation column key is now refused (`422`) instead of stored with a warning. A stored template that already carries one of these must be repaired before it can be saved again. Templates authored before this release that the `/check` report did not flag are unaffected.
- **The canonical URN is `urn:facet:<domain>.<Doctype>.<id>`.** The previous `urn:facet:<domain>:<Doctype>:<id>` form is no longer emitted. **Document content in the JSONB store does not change** — a reference field still holds `domain.Doctype.id` — so no data migration runs. The `links` column, however, is not recomputed by the upgrade: links and back-references written before this release keep the old colon form and no longer resolve. Re-link the affected documents after the upgrade (a save recomputes a document's links). Instances that do not depend on existing back-references need no action.

### Configure

- **The Configure shell is gated per section.** Each top-level section of `/Configure/*` has its own key — domains and doctypes `update core.DocType`, apps `update app.App`, access `update iam.Roles`, currencies `update core.Currency`, audit and platform `read *.*`. A role opens any section whose key it holds; the sidebar and the command palette render only those, and a typed URL under a section the role lacks answers `403`. Before, the whole shell required `update core.DocType`, so "let this person manage roles" also granted "change every doctype schema". A bare `/Configure` lands on the first available section. An access-steward role (role and account writes plus the `read core.DocType` / `read core.Domain` metadata reads, no schema write) is now a working recipe.

### Documents

- **The URN grammar is one dotted path.** `urn:facet:crm.Company.crm.Company.1` replaces `urn:facet:crm:Company:crm.Company.1`, so a document's canonical URN, the URN its reference values produce, and the URN a client derives from a listed id agree. `resolve_refs`, back-references, inline links, the comment mention scan, and the frontend reference parser all follow the same form. A seeded row whose stored id is itself qualified no longer becomes unresolvable.

### Doctypes

- **Publish relinks the child doctype a view relation names.** A `core.DocumentView` `relation` node carries the child doctype it lists in its own `doctype` property, and publish only rewrote `parent_doctype` — so a draft's view landed on the live domain still naming the draft (`_06h2….Member`). The edit form then resolved no child definition, showed `Schema unavailable` on every row, and refused the save. Publish, `Draft.create_from`, overwrite publish, and the portable import now rewrite that `doctype` to the target domain through one shared helper (`PublishGate.relink_document_view_template`), at any depth inside the template; cross-domain targets are untouched. A view published before this release can still carry a stale id — re-save it (or re-publish its domain) to repair the stored template.
- **Import validates every bundled row.** The portable-domain import runs the write door's structural pass (defaults, normalization, required, unknown, server-owned, read-only, and type checks, enum membership) on each row, so an enum value outside the declared set, an undeclared field, or a missing required field no longer lands in a live domain. Reference existence stays unenforced on purpose: a domain may be imported in several parts, so a row may name a target that arrives in a later bundle. The import also hydrates the currency registry before validating, so bundled money values resolve their ticker.
- **A same-version doctype edit is gated on what it changes.** The same-version guard fired on the presence of a `migrations` map in the incoming definition, so a `GET` → `PUT` round-trip that echoed the stored map was refused. It now fires only on a key the stored map lacks.
- The unique-field precheck names the affected **row** count, not the number of duplicated values, renders a duplicated empty string as `⟨empty⟩`, and gets singular and plural right.

### Document views

- **A template must be valid to be stored.** Unknown node types, an unknown `relation.source.rel`, and duplicate relation column keys are errors at every authoring door (`POST …/document_view` and the flat `PATCH`), not warnings. A view's `kind` name may still be custom.
- **A `capsule` bound to a reference renders the target's display name** instead of the raw stored id, matching what a `field` node shows. `input-list` on an array-of-reference is refused at authoring until a picker-based list editor exists — the string chip editor could not round-trip the value.
- **A relation-table row opens its own document.** Every row is a click target; a filter-source row (no single reference field) opens the document it represents and reaches the default peek.
- A `dict` and a scalar-item `array` entry keep their declared type, so `$value` renders typed (enum badge, money, reference capsule) instead of raw text.
- **The fallback form renders a `file` field through the uploader** instead of a text box holding the artifact id.
- **An enum value renders its declared label.** A list cell, a status chip, and an array item all read `values[].label` before falling back to the humanized key, so the same value reads the same everywhere.

### HTTP API

- **`POST …/export` refuses a request body.** The flat export route reads its filters from the query string; a non-empty body now answers `422` naming `…/export_view`, which takes a JSON payload (columns, sort, filters). Before, a body was silently dropped and the export ran unfiltered with `200`.

### Assistant

- The conversation rename door answers again. `PATCH /Api/assistant/conversations/:id {"title": "…"}` failed with a parameter-type error; the bind is now cast to text, the same fix the automatic first-turn title already carried.
- The domain-builder agent's view tools name their required arguments (the template for a document view, the surface for a collection view, the exact qualified doctype id), so `preview_view` and `create_document_view` stop failing on a missing conditional argument.

### CLI

- **`connect` works on a `dev:install` stack.** The generated `facet.config.json` carries only targets; `app` and `outDir` are now optional at load and required only by `deploy`, `releases`, and `rollback`. `connect`, `host`, `apikey`, and `whoami` read the target alone.

### Fixed

- **The Configure shell no longer crashes on a role that holds both currencies and audit.** The sidebar keyed its sections on the heading, and those two share the SYSTEM heading (`each_key_duplicate`, blank page). It keys on the section id.
- The app detail Settings tab reveals its API-key controls as soon as the client type is switched to confidential, instead of after a reload.
- The domain selector carries an accessible name in the collapsed sidebar rail.
- The domain-selector label no longer leaves a `button-name` accessibility violation on the dashboard.
- **The grid creates a child through the parent.** A `member_of` doctype's ghost row appends the parent column when the view config omits it, holds the draft until the parent is named (the same required gate the create form applies), and sends the create through the parent's nested route — the flat POST the backend refuses with `422`. A definition whose `children` entry no longer declares the relation answers the create form's broken-link message before any server call. Existing rows keep the parent column read-only.
- **The grid's reference picker opens its record menu outside the grid.** The menu's portal flip scheduled the placement before the showing flag settled, and the guard read the stale value, so the menu never left the cell and a short grid's scroll box cut it to nothing. The flip now assigns the flag first, the portalled menu spans its field's width, and the cell's failure label joins the portalled panels.

### Documentation

- The OAuth rate limiter is documented as a **fixed** 5-minute window, which is what it is.
- `mcp.md` scopes the bare-`role` `400 invalid_request` to the MCP branch; the app-delegation branch refuses with `access_denied`.
- `mutation.md` names the `session` → `facet` label the audit UI renders.
- `doc/packages/release.md` documents the npm version-bump workflow: the per-package `package.json` is the only place a package version lives, a tag is not proof of a release, and the project version moves independently.

## 0.2.3 — beta (2026-11-29)

The new documentation site, a performance pass on the paths the 2026-11-27 load review flagged, a new grid listing surface, and a developer-focused CLI. The grid creates rows inline and resizes its columns, filter bounds accept relative dates, and the domain-builder assistant no longer edits core doctypes without an explicit opt-in.

**Deployment notes**

- No new migration file. Migration `0001` gained the `idx_projections_doctype_created_at` index in its `-- UP` section, so a fresh database creates it. An upgraded instance does not re-run `0001` — the index is missing there and a doctype-wide `sort=-created_at` list keeps the slow plan. Create it once by hand:

  ```sql
  CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_projections_doctype_created_at
      ON projections (domain, doc_type, created_at);
  ```

- The per-field extended statistics objects (see Performance) ride the index lifecycle: created with a field index, dropped with its last btree variant. Indexes that already exist keep running without one until the index is rebuilt or a new variant is added.

### Workspace UI

- **The grid listing surface.** `core.CollectionView` accepts a `grid` surface, enabled in the surface picker beside table, kanban, and calendar. The backend gate (`CollectionViewGate`) checks the grid's columns, summaries, editable flags, frozen boundary, filters, and sort; the listing loads rows continuously behind a scroll sentinel, merges them by id, and patches live WebSocket frames in place. Create from the grid (below) rides the same surface. A table or grid listing of an owned child (`member_of`) shows a read-only parent column that opens the parent document.
- **Create from the grid.** The grid surface gains a ghost line under the rows (the `allow_create` view flag AND the viewer's flat `create` grant): a `+` gutter, a "type to create" prompt on the first writable column, and the declared defaults previewing in the cells. Excel keyboard flow: typing opens the per-type editor from the create grant, Tab walks right, Enter commits; booleans stay inert until the row exists. The draft holds only committed values and the create body drops empty keys, so the server defaults apply; the create fires once the exposed required fields are filled, and the server re-checks everything on the POST. A `422` keeps the draft under error frames on the cells the details name; a `403` reverts, toasts, and locks the line off for the session. On success the row appends, a refetch restores the canonical order, and the fresh ghost line below takes the selection. The unsaved line reads red — the faint danger tint holds while the draft is staged, a create flies, or a `422` refusal stands, and drops when the create lands or Esc clears the draft.
- **The gutter is the row's commit status.** The line number yields to a spinner while the row has a write in flight — one edit, a pasted block (every touched row), or the ghost line's `+` on a create — and takes the danger tint with the first failure's tooltip when a write fails, the number staying so the row keeps its anchor. A success returns the plain number. Rejected writes keep the typed values in place (fix-and-retry, Esc is the explicit revert); the auto-revert stays a `403`-only contract. A failing cell also carries a floating failure label with the reason: the fields the `422` details name speak through the validation catalogue (format, duplicate, range), and the label holds only while the pointer sits on the cell. The grid's inline panels (enum listbox, floating editor frame, failure label) flip before paint when the grid's scroll box would cut them — upward when the room above holds them, right-aligned when the box cuts their right.
- The `/check` report — and the domain-builder agent's check tools — carries a warning when a show or form view template omits fields of the doctype. The show view requires every field except write-only ones; the form requires every editable field. Views without a template are skipped. The warning catches a doctype edit that left the views behind.
- **Grid resizing and open.** Each grid header cell carries a drag handle on its right edge; the drag clamps to 80–500px and the widths persist per view beside the view's filters. Hovering a row's gutter swaps the line number for a button that opens the peek drawer, and Mod+Enter opens it from any cell.
- **Smaller workspace changes.** Import and Export fold into one toolbar menu. Table, grid, relation, audit, and indexes listings stripe their rows. The domain selector hides all three bootstrap domains (`core`, `iam`, `app`). Filter chips size to their content and debounce value edits. The history and audit detail panes share one layout: a version chip, a copyable mutation id, the acting role as a human label, and an "in N updates" note when write-time coalescing folded updates into one mutation.
- **Reference filter search.** The filter bar's reference chip searches the target's search corpus instead of its display field, so a target without a text-search display field no longer answers `422`, and duplicate labels are disambiguated. A failed search shows an honest no-results state.
- The quick view scrim now paints above the grid's sticky header.

### HTTP API

- **Relative dates in filter bounds.** Every datetime-like bound accepts a relative value in place of an ISO-8601 one: `datetime` and `date` fields, the `created_at` / `updated_at` / `deleted_at` system columns, `period` / `dateperiod` range bounds, audit `emitted_at`, and assistant conversation timestamps. Grammar: `[+|-]<n><unit>` with units `y mo w d h m s` — `m` is a minute, `mo` a month, a leading `-` is the past. Months and years are calendar steps with a day clamp (`-1mo` from Mar 31 is Feb 28); weeks and below are fixed-length. On a date field the bound truncates to the UTC calendar day: `__lte` widens to the end of that day and `__gt` narrows to its start, the other operators stay exact, and a time-of-day unit against a date field answers `422`.

### Assistant

- `update_doctype` refuses a `core`-domain doctype unless the call passes `unsafe_core_edit: true`. The tool description and the system prompt warn that such an edit can break the application or block a future migration. The seed corpus reverts the tool change on the next boot.

### CLI

- **`setup-dev`** scaffolds, starts, and seeds a local dev instance from the GHCR images — no repository clone. It writes `compose.yml`, `config.dev.yml`, `.env` (mode 600), `Caddyfile.prod`, `facet.config.json`, and a `.gitignore`, then fetches the user's API key.
- **`connect`** signs in over OAuth and can issue a user-owned API key pinned to the active role, stored per folder (mode 600, gitignored). **`apikey`** prints the stored token for shell substitution. **`host`** prints the resolved instance URL with no trailing slash, so a request URL stays in one piece next to `$(facet-cli apikey)`.
- A new image-only compose stack (`docker/compose.ghcr.yml` + `docker/.env.ghcr.example`) pulls the published GHCR images and never builds. A `v*` release attaches `compose.yml`, `Caddyfile.prod`, and `.env.example` to the GitHub release, so an install needs no clone.
- **The API-key step works on the dev config.** `facet.config.json` accepts a config with no `app`/`outDir` — those are deploy-only, and `deploy`, `releases`, and `rollback` enforce them. `dev:install` writes a targets-only config, so `connect`, `host`, `apikey`, and `whoami` no longer fail with `has no "app" value`.

This CLI work ships in `@facetapp/cli@0.3.0` (tag `cli-v0.3.0`). The targets-only config fix follows in `0.3.1` (tag `cli-v0.3.1`).

### Performance

- The 2026-11-27 load review closes three hot spots. Mutation coalescing deletes the folded row through its full primary key — the predicate named only `id`, could not use the key, and scanned the whole index (254 ms on a 2.6 M-row log). Doctype-wide `sort=-created_at` lists plan to the new `created_at` index instead of a parallel seq scan over the whole doctype. Equality filters on indexed fields use extended statistics objects created alongside each per-field btree index, so the planner stops preferring the primary-key walk of the default order.
- Import decodes and applies one row at a time inside the transaction instead of buffering every row's JSON tree — a 100k-row import peaked near 2.8 GB RSS and never released it between jobs. Each event's cause is buffered as a struct and serialized at flush, and one GC pass per job settles the high-water mark. Atomicity is unchanged: the whole file lands or nothing does.

### Fixed

- **Grant intersection.** A domain-wide role line (`{"on": "equipment", "action": "*"}`) or any ancestor line now intersects an app's grants. `Grant#covers?` compared paths as points and required the grant path to prefix the permission path, so the consent screen silently dropped such roles and key issuance refused them, while the same line worked on person channels. Observable on deployed instances: roles that previously vanished from consent screens or refused key issuance now qualify.
- **The sign-in form responds again under the 0.2.2 CSP.** The SvelteKit start shim is emitted at render time as a bare `<script>` tag, so the `script-src 'nonce-…'` policy blocked it: hydration never ran and every control was inert — the form fell back to a native submit that only reloaded the page. The shim now carries the nonce like the theme script.
- A connection whose statement was cancelled no longer returns to the pool with pending frames. The next user of the connection read them as its own answer and the driver reported a column type mismatch on a column it never selected. The pool discards such a connection and opens a clean one.
- **Grid cell editors.** Money and Reference editors ignored the typed seed character, kept the keyboard focus, and clipped their popovers against the cell and the scroll container. The editors now seed, take the focus, and flip their popovers into the room the grid leaves. The enum and reference pickers render outside the grid box, and an open editor commits when the grid scrolls or resizes.
- **Doctype and view editors.** The doctype field and type editors mutate a working copy and report each edit through `onchange`, so a form no longer writes through a prop it does not own. The value-template nodes (`DvtInputMoney`, `DvtInputText`, `DvtInputPeriod`, `DvtInputDateperiod`) pass `value` and report through `onchange` for the same reason.
- **Calendar.** The month window anchors on day 1 of the current month; a mid-month anchor shifted the grid start by a week and dropped the month's last week. The maintenance-task seed, the filtered-by-status stories, and the reserved range-bar lane follow the same anchor.
- Milkdown no longer leaks its editor when the component unmounts mid-create, and it flushes the last keystrokes. `bits-ui` moves to `2.22.0` (`svelte-toolbelt` `0.10.7`), which ends the `derived_inert` warning flood. The storybook run is quiet: the remaining warnings and the mock data source's money/date-range confusion are fixed at their cause.

### Documentation

- The documentation site is rebuilt: five top tabs (Discover, Use, Build, Admin, Reference), the Brightwater Rentals running example carried through the pages, screenshots and theme-aware illustrations, a CLI-first quick start, and French translations beside the English pages. Every old URL answers a redirect — 288 of them. Request examples authenticate through the CLI (`$(facet-cli host)`, `$(facet-cli apikey)`) instead of placeholder credentials.

## 0.2.2 — beta (2026-11-26)

Workspace authoring and a security sweep. A new doctype starts with zero collection views, kanban boards gain per-view lane control and card moves, forms edit multi-reference fields as chips, and the 13 confirmed findings of the 2026-11-25 external security review are closed.

**Deployment notes**

- No new migration file.
- Compose deployments require `JWT_SIGNING_KEY` — a P-256 private key in PEM form (see `docker/.env.example`); the stack refuses to start without it. The backend reads the variable straight from the environment: without it, every boot minted a temporary signing key and each restart invalidated outstanding access tokens.
- The Caddy frontend now sets HSTS, `nosniff`, a content-security policy, and anti-framing headers; self-managed reverse proxies may want the same.
- The embedded seed corpus changed (email-id mentions). The next boot after the rebuild reconciles the drifted `core.Comment` script — no action beyond the normal rebuild and restart.

### Security

- iam — route identity comes from the verified auth context; every JWT claim read verifies the ES256 signature; change-password gains a per-account throttle; `/Api/iam/refresh` refuses app-scoped sessions; one live MFA challenge per account with a creation cap, and lockout blocks all.
- document — the field-visibility gate runs on filters and sorting (`403`) on the list and export paths; per-document sidecar handlers bind the sidecar target to the URL host record (non-disclosing `404`).
- oauth — `allowed_origins` validates at create and update (a bare origin, `https` on any host, `http` on loopback only); the MCP branch re-checks the redirect shape at consent and at code issue.
- lua — `string.find` / `match` / `gmatch` / `gsub` refuse an over-size subject or an over-complex pattern (more than 8 quantifiers) before the C matcher runs, closing the pattern-match time-limit escape.
- webhook — the transport dials the gate-checked IP while keeping the hostname for SNI and `Host`, closing the DNS-rebinding window.
- frontend — chat markdown applies a link and image scheme allowlist.

### Workspace UI

- **No default collection view.** A new doctype starts with zero views. The listing shows a starter screen — one card per layout (table, kanban, calendar) — that opens the view editor with the surface preselected; a view created there starts as a **personal** view. Without `create` permission on views the starter shows a note. Views created by earlier releases (the seeded `All Records`) remain; deleting the last view now stays deleted — the boot seed no longer recreates it.
- The doctype `/check` report (and the domain-builder agent's check tools) carries an `:info` notice — not a warning — when a doctype has no collection view.
- The grants editor renders named-action pills on child doctypes too. A custom action declared on a member-of child was ungrantable through the UI — the app token's effective scope never carried it and every invocation answered `403`. Activating a pill on an inherited child keeps the inherited level.
- **Kanban lane control and card moves.** A values-mode board orders and hides lanes per saved view (`config.kanban.lane_order`, `hidden_lanes`), and cards move between lanes by drag & drop when the view opts in (`allow_move` — absent keeps the board read-only, so deployed views are unaffected). A move writes the target lane's value through the document update path, gated on the viewer's update permission; lanes without a single writable `field__eq` filter accept no drops. Moves are optimistic and revert with a toast on failure. The kanban editor gains the lane list (visibility toggle, move up/down); hiding every lane blocks save.
- **Multi-reference fields edit as a chip list.** A `collection: true` reference field renders each stored target as a removable, hydrated capsule, with an embedded picker as the add control; a repeated target shows the same duplicate message the backend enforces. The fallback form renders it for `collection: true` references and arrays of reference too. Array bindings inside form templates stay read-only — `collection: true` is the supported declaration for an editable multi-reference field.
- Escape closes the peek drawer. When the drawer was reached through a reference, the first press walks back one entry of the nav stack and the next closes the drawer; loading, error, and tombstone states close too. An Escape a picker inside the drawer already handled is untouched.
- Reference picker — `Enter` no longer wipes a fresh pick (the chip row answers only its own keyboard events), focus moves to the chip row so the keyboard flow keeps working, and an embedded picker without a `Field` label names its combobox from the placeholder.

### HTTP API

- Child lists paginate. `GET /Api/:domain/:doctype/:id/:rel` now forwards the full list grammar — `page`, `items`, `sort`, `filters`, `select`, `scope`, `deleted`, `aggregate`, `field` — with the flat route's validation and defaults (`page: 1`, `items: 100`). Before, the route fixed page 1 at 1000 items and ignored every other parameter. Clients that passed `page` / `sort` to a child list and relied on the fixed answer must pass no parameters to keep the old (unsorted, first-page) shape. Child-list ETags changed value once (the fingerprint now covers page/items/sort); clients holding `If-None-Match` take one 200, then stable. Sidecar lists stay unpaginated.

### Audit

- Successful token refreshes stop writing `iam.LoginEvent` rows. A refresh ran on the 15-minute access-token clock, so an active session wrote four permanent rows an hour — rows nothing consumed and that 180-day retention never freed (a `LoginEvent` holds a single mutation, and the compaction cut refuses `idx <= 1`). One log line per refresh (`facet.iam.refresh` / `facet.oauth.refresh`) carries the trace instead; the security events (`refresh_reuse`, `refresh_failed`, lockout) stay. Code-only: historical rows are untouched.

### Fixed

- `GET /Api/:domain/Domain/:id/check` answered `500` (`DB::ColumnTypeMismatchError`) when a doctype's view declared a children-source relation — the view-template validator ran its nested query through a result set that was still open and desynced the connection.
- A denied draft-from names the requirement — "You must be an editor of domain 'X' to create a draft from it" — instead of a bare `403`.
- Mentions notify email-id accounts. Account ids are the account's lowercased email, but the comment scan, the notification queue, and document links all assumed a 26-char ULID, so a mention of a real account never notified. No retroactivity: an existing comment notifies when its body is edited again.

## 0.2.1 — beta (2026-11-24)

Post-release hardening. The first deployed instances exposed data-integrity, security, storage, and settings defects; this release closes them and lands the first usable npm packages.

**Deployment notes**

- No new migration file. `0001` and `0005` were edited to fold the unreleased `0012`–`0015` (which never ran on a deployed instance). A fresh database gets the final schema directly. A database that already ran `0001`/`0005` is unaffected.
- Lua limits and the snapshot interval moved to new defaults. Raise `lua.instruction_limit` / `lua.memory_limit_mb` / `lua.time_limit_s` (1M / 32 MB / 0.5 s) and `snapshot_every` (10) in `config.{env}.yml` if your hooks or scripts need the old budgets.
- `localization.default_timezone` now defaults to `auto` (the browser zone) instead of `UTC`.
- The backend image now ships `tzdata`. Re-pull the image; a non-UTC timezone setting answers `422` on the old image.
- Same-actor, same-channel plain document updates inside 3 minutes fold into one mutation row (`mutations.coalesce_window_minutes`, `0` disables). Set it to `0` if you depend on one mutation per request.

### Data integrity and security

- Document update — the update path locks the projection row (`FOR UPDATE`) before it authorizes, reads, and persists, closing a lost-update race that also affected Lua `document.update`, IAM patches, and app deploy.
- Named-id create — a transaction-scoped advisory lock serialises concurrent creates that derive the same id (account email, role name), so the second answers `409` instead of a silent duplicate success (fixed a duplicate OIDC provisioning).
- `unique: true` — a doctype update that adds the flag scans live rows and answers `422` naming the duplicates; the race window maps to the same `422`.
- CSRF — a new global handler answers `403` when a cookie-session request with a non-safe method lacks `X-Requested-With`; Bearer / DPoP requests without the session cookie stay exempt.
- RBAC scope gates — one SQL compiler now serves every surface. A `$parent_id`-scoped permission authorizes the single-document path (it denied every read, update, delete, and action before), `$parent_id eq $null` means root rows only on that path, and a missing row answers the non-disclosing denial.
- Lua sandbox — instruction, time, and memory budgets are per engine (they were shared class variables), and memory accounting works again. A hook refusal no longer leaks an open transaction and the projection row lock.
- Collection view gates — `config` is validated against the parent doctype at both write doors; `template` and `config` replace on write; `/check` warns on unservable group-by / discriminator fields.
- The audit route admits only the keys it reads (`422` otherwise); connection-level errors answer `503` naming the dependency; lowercase `/healthcheck` and `/metrics` answer `404` on every method.

### Storage (S3)

- Artifact serve and upload bypass two broken `shrine` S3 methods and use the `awscr` client directly: S3 reads return the object bytes (every S3 artifact served a truncated `200` before), uploads send an exact byte `Content-Length` (binary uploads failed at random), and a missing key answers `404` instead of `500`.
- New `Cron::ArtifactGrantPrune` removes artifact grants after a retention window past `expires_at`.

### Assistant

- Parallel agent threads — the chat panel keeps live turn state per conversation; switching conversations mid-stream is instant and several conversations can generate at once.
- Queued sends — a message typed while the agent works queues FIFO per conversation and drains when the turn settles; the composer stays editable with a queue hint, and the composer locks while an orphaned turn runs.
- Conversation titles — a conversation auto-titles from its first user message; `PATCH /Api/assistant/conversations/:id {title}` sets or clears it.
- Composer — `Enter` sends, `Shift+Enter` inserts a newline, `Ctrl`/`Cmd`+`Enter` still sends, and an IME composition `Enter` never sends.
- The workspace assistant is reachable on the Configure shell (`Mod+I` and the palette).
- `ok: false` tool results replay as errors instead of assistant text.
- Domain-builder tools gain `check_domain`; `check_doctype` names `CollectionView` configs, and a missing-argument error asks for a complete re-emit.
- A first-turn title write no longer answers `500` (`jsonb_build_object` could not infer the parameter type).

### Workspace UI

- List views — drag-reorder columns from the table header; the column picker offers computed fields; sort, filters, search term, and page size persist per view in `localStorage`.
- Array fields render as capsule chips instead of raw JSON in the table surface.
- Kanban surfaces fill the page and lanes scroll (cards keep their natural height).
- Saved collection views gain a delete affordance with a confirm; the DVT editor and the drafts surfaces refetch after external edits and navigation.
- The grants editor reads the canonical `create`/`update` grants, so grants authored outside the editor no longer render as `none`.
- `@` picker — `Enter` confirms the candidate while the popup is open; the next `Enter` sends.
- The minimized assistant bar is movable and resizable, with per-device persistence.
- The audit renders `LoginEvent` rows by label (they stored a NULL `display_name`), and `core.Comment` gains a `quickView` fixture.
- One money formatter (a value rounding to zero drops its sign); one column-label rule (`label` → `title` → humanize); file cells resolve the cached filename.

### Settings and timezone

- The backend image ships `tzdata`, so a non-UTC `core.timezone` setting saves instead of answering `422`.
- The `auto` timezone sentinel is a legal stored value and the default (`localization.default_timezone`); the settings page stores it verbatim and reverts the select on a failed save.

### Audit

- `iam.LoginEvent` attributes the resolved account as the actioner (synthetic principals keep `system`); `account_id` gains an equality filter and rides the boot seed reconcile on deployed instances.

### Packages

- `@facetapp/cli` `0.1.0` — deploys a static build folder as a new app revision, lists and activates revisions, and manages sign-in.
- `@facetapp/sdk` `0.1.0` — TypeScript SDK: documents, queries, actions, child collections, sidecars, aggregates, history, rollback, restore, backrefs, realtime, artifacts, and the caller's permission manifest. Zero runtime dependencies. First publish.
- `@facetapp/chat` `0.1.0` — the assistant chat as two custom elements, a `FacetAssistant` facade, and the driver layer. First publish.

### Fixed

- CI — the spec binary and the e2e backend build link with `--no-export-dynamic` (ELF symbol-version overflow), and the spec suite exports `DATABASE_URL` on a fresh checkout.

## 0.2.0 — V1 beta (2026-11-20)

First public beta: a document store with event sourcing for mid-sized organizations.

### Stable in this beta

- Document store — domains, doctypes with typed fields, JSONB projections
- Event sourcing — append-only mutation log, history view, rollback and restore
- RBAC — roles, named scopes, context sets, enforcement on every surface; an `anonymous` role served to credential-less API requests (read-only by default, seeded with `core.Currency`); process-local role content cache with event-bus invalidation
- IAM — accounts, passwords, TOTP MFA, sessions, JWT, static API keys, OIDC federated login
- Integrations — Redis event bus, webhooks with signed delivery and a reconcile backstop, background jobs, cron, domain hooks, WebSocket live bridge, cross-domain replication, sidecar doctypes, document import and export, transactional email
- Storage — artifact store with signed grants, operator download path and audited force delete (`iam.ArtifactEvent`), secret store
- Web application — table, kanban, grid, calendar, markdown, form, show, and relations surfaces; saved views; filter bar; notification centre; audit log UI
- OAuth 2.1 authorization server — PKCE authorization code flow for external apps; the `facet` CLI signs in through it
- App hosting — build upload through `facet deploy`, deployment serving, and host dispatch
- Domain-builder assistant — LLM-guided authoring of doctype definitions, views, and fixtures
- Workspace assistant — in-application chat with tool access to the workspace
- MCP resource server — tool access for external agents under one pinned role, with RFC 7591 dynamic client registration for MCP clients
