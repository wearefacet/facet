# App System

`app.App` is a seeded core doctype that registers an external application which uses Facet as its data and identity source. An App never runs inside the Facet process and never touches the database directly. The registration schema (Phase 1), the grant resolution engine (Phase 2), the Layer-1 enforcement at the service layer (Phase 3), the OAuth authorization-code flow (Phase 4), refresh/rotation/revocation (Phase 5), and audit + observability attribution (Phase 6) are shipped.

**Source files:**
- `data/seeds/app.App/definition.yml` — doctype definition
- `data/seeds/app.App/script.lua` — lifecycle hooks (`create` hook autogenerates `client_id`; both hooks carry the app-scoped guard; both hooks validate `redirect_uris` and the headless coherence rule)
- `src/app/field_guard.cr` — `App::FieldGuard`: app-scoped protected-field guard and own-row ownership guard
- `src/app/origin_policy.cr` — `App::OriginPolicy`: `allowed_origins` shape and ownership rules
- `src/app/deploy.cr` — the deploy route (`POST /Api/app/:id/deploy`)
- `data/seeds/app.App/documents.yml` — the seeded `facet-cli` app document
- `data/seeds/iam.Roles/documents.yml` — seeded roles (`admin`, `editor`, `viewer`, plus the scoped roles)
- `data/seeds/core.Domain/documents.yml` — the `app` domain row (added alongside `core` and `iam`)
- `db/migrations/0010_api_keys.sql` — the `api_keys` table, including the nullable `app_id` column + partial index (app-owned keys; folded into the create-table migration pre-release)
- `src/app/address.cr` — `Facet::App::Address`: slug rule, `app_hosting.domains` config parser, derived hosts/origins, wildcard reservation and exceptions, `/Api/iam/me` encoding
- `src/util/hostname.cr` — shared bare-hostname validation and normalization
- `src/app/service_accounts.cr` — idempotent service-account provisioning for backend apps
- `src/app/api_keys.cr` — app-owned key issue/rotate/revoke/lookup
- `src/app/routes.cr` — `POST`/`GET`/`DELETE /Api/app/:id/api-key`
- `src/oauth/redirect_uri.cr` — `OAuth::RedirectUri` — the `redirect_uris` request-time match (exact + loopback port wildcard); the shape rule itself lives in `Util::RedirectUri` (`src/util/redirect_uri.cr`)
- `src/rbac/grant.cr` — `Grant` value type (target + action declarations)
- `src/rbac/app_scope.cr` — `AppScope` and `EffectiveScope` value types
- `src/rbac/grant_resolver.cr` — pure grant ∩ role resolution
- `src/rbac/auth_context.cr` — `AuthContext#app_grant` and `app_grant_permits?` pre-check (Phase 3)
- `src/rbac/read_enforcer.cr` — read-side Layer-1 pre-check (Phase 3)
- `src/rbac/write_enforcer.cr` — write-side Layer-1 pre-check (Phase 3)
- `spec/app/registration_spec.cr` — create, update, grants round-trip, origin gate, and RBAC specs (Phase 1)
- `spec/app/origin_policy_spec.cr` — unit tests for `App::OriginPolicy` shape and exact scheme/host/port ownership
- `spec/app/address_spec.cr` — slug rule, `app_hosting.domains` parsing, template validation, payload encoding
- `spec/app/auto_hosting_spec.cr` — derived hosts and origins: host cache, reserved custom hosts, ambiguity drop, OAuth automatic address, `no_asset` exclusion
- `spec/app/api_keys_spec.cr` — service-account provisioning, key issue/rotate/revoke, app-scoped enforcement and attribution specs
- `spec/rbac/grant_resolver_spec.cr` — pure unit tests for the resolution engine (Phase 2)
- `spec/rbac/app_enforcement_spec.cr` — service-layer integration specs (Phase 3)
- `spec/support/app_helper.cr` — `seed_app_doctypes(db)` helper that restores the seeded definitions wiped by the per-example TRUNCATE; `seed_facet_cli_app(db)` seeds the `facet-cli` app document
- `spec/app/cli_app_spec.cr` — `facet-cli` seed round-trip, grant ∩ role resolution, the API-key refusal on the seeded app, the app-scoped guard specs, and the redirect-URI / headless hook specs
- `spec/oauth/redirect_uri_spec.cr` — unit tests for the `redirect_uris` shape rule and the match

---

## Why grants live in document content

A grant is policy, not secret material. It belongs in the append-only event log exactly as a role's permission manifest does. This gives the system audit of grant changes for free (who widened an app's reach, when, from what), RBAC on editing, Lua validation, and WebSocket invalidation. When confidential clients arrive in a later phase, `client_secret_hash` is the thing that belongs in a side table — secret material must never enter an append-only log that cannot be erased.

Resolution always loads the full grant set, so a child doctype would add nested-route ceremony for no benefit. The `grants` field is cached per request, in the same way role permissions are.

---

## Fields

| Field | Type | Required | Notes |
|---|---|---|---|
| `slug` | `string` | yes | DNS-safe single label. `^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$`, max 63: lowercase letters, digits, and inner hyphens, with no leading or trailing hyphen. Marked `unique`. Operators `eq`, `match`. |
| `name` | `string` | yes | Shown on the consent screen and in admin listings. |
| `description` | `longtext` | — | Shown on the consent screen. |
| `client_id` | `string` | no | ULID, autogenerated by the `create` hook. Marked `read_only` and `unique`. Not `required` (would conflict with `read_only` at validation time). Present on every stored document because the hook always writes it. |
| `client_type` | `enum` | — | Values `public`, `confidential`. Defaults to `public`. A `public` app is a browser-only client (PKCE + DPoP, consent screen, no secret). A `confidential` app adds a backend component: it signs in through the consent screen like a `public` app and can additionally authenticate as itself through an app-owned API key. Both types appear in the launcher. |
| `redirect_uris` | `array(string)` | — | Absolute URIs. Scheme rule: https on any host; http on a loopback host only (`localhost`, any `*.localhost` subdomain, `127.0.0.1`, `::1`) — the native-app loopback carve-out (RFC 8252): a local redirect needs no TLS setup, and http on loopback never leaves the machine. Request time matches a presented URI exactly, except that an entry whose port is `*` (http loopback hosts only) matches any port — RFC 8252, the OS assigns the local listener's port — and an entry that carries no path matches any path. Any other `*` is rejected at write time by the Lua hook. The app editor composes one entry per domain at a shared callback path (default `/oauth/callback`). When `app_hosting.domains` is configured, an active app that is not `no_asset` also accepts its derived automatic origins with any path; those entries are computed at request time and are not stored. A redirect URI's scheme + host + port also owns matching `allowed_origins` entries (a `*` loopback redirect port owns any loopback port). App-scoped callers cannot modify this field. See `Util::RedirectUri`, `OAuth::RedirectUri`, and `OAuth::Authorize`. |
| `allowed_origins` | `array(string)` | — | Origins permitted for CORS on the token endpoint and the API. Each entry is a bare origin — `scheme://host[:port]` — with no path, userinfo, query, fragment, or wildcard; `https` on any host, `http` on a loopback host only. Owned by the app: the origin's scheme, host, and port must match the custom `host` (`https`, no port), one of the registered `redirect_uris` (matching port, or any port for a `*` loopback redirect port), or an automatic origin derived from `app_hosting.domains` (unless `no_asset`, port included). A loopback origin is not accepted for every app: it is owned only when one of those rules is loopback. Validated at create and every update by the `create`/`update` Lua hook (`util.valid_origin` and `util.origin_owned`), so changing `host`, `redirect_uris`, or `no_asset` re-checks the stored origins. `OAuth::OriginCache` and `OAuth::Authorize` apply the same ownership predicate and skip an unowned stored entry. The CORS handler echoes the origin without credentials. The list may hold several origins. When `app_hosting.domains` is configured, the automatic origins of an active app that is not `no_asset` are also allowed for CORS; they are derived at read time and are not stored in the document. App-scoped callers cannot modify this field. |
| `status` | `enum` | — | Values `draft`, `active`, `disabled`. Defaults to `draft`. App-scoped callers cannot modify this field. |
| `no_launcher` | `boolean` | — | Defaults to `false`. When true, the app never appears in the dashboard launcher. For headless registrations — a CLI tool is reached through its client. |
| `no_asset` | `boolean` | — | Defaults to `false`. When true, the app is not a deploy target: the deploy route refuses it, and the Lua hook rejects a `host` (nothing is ever served). App-scoped callers cannot modify this field. |
| `compatible_roles` | `array(string)` | — | Optional list of `iam.Roles` ids. **Metadata only** — used to filter the launcher. Never consulted during authorization. App-scoped callers cannot modify this field. |
| `owner_id` | `reference` to `iam.Account` | — | Used for listing and launcher scoping. Not a permission grant. App-scoped callers cannot modify this field. |
| `service_role_id` | `reference` to `iam.Roles` | — | The role a backend app authenticates as. Set from the wizard's permissions step, or from the app's Settings tab when an app flips to `confidential` after creation; the key-issuance path pins it as the service account's single role. Effective permission is grant ∩ role, computed per request. A write that lands this field is bounded by the caller's authority (`RBAC::RoleAuthority`): the pinned role's level must not exceed the caller level, and every grant line must be implied by the caller's role. App-scoped callers cannot modify this field. |
| `service_account_id` | `reference` to `iam.Account` | — | The machine identity (`service_account: true`) a backend app authenticates through. Written by the key-issuance path only; absent for frontend apps. App-scoped callers cannot modify this field. |
| `active_deployment` | `reference` to `app.Deployment` | — | The build served at this app's host. Written by the deploy route's activate step; rollback is a PATCH pointing at an older deployment. Absent until the first deploy. App-scoped callers cannot modify this field. |
| `host` | `string` | no | Optional custom hostname Facet serves the app at (e.g. `hr.app.company.tld`). Marked `unique`. The automatic slug-derived address from `app_hosting.domains` keeps answering. Shape and reserved-host rules are in the Lua hooks; see "Deployment serving". A host reserved by a configured apps wildcard is refused unless listed in that entry's `exceptions`. Edited on the app's Settings tab (optional; empty clears it) or with a plain `PATCH app.App` — every channel passes the same hook validation. App-scoped callers cannot modify this field. The deploy flow sets `active_deployment`, not `host`. DNS records and TLS certificates are the deployment stack's responsibility (nginx or Caddy). |
| `assistant_enabled` | `boolean` | — | Defaults to `false`. Master switch for the app's assistant (see "Per-app assistant"). App-scoped callers cannot modify this field. |
| `assistant_prompt` | `longtext` | — | Optional app-specific instructions. Baked into the assistant system prompt at conversation creation; empty appends nothing. App-scoped callers cannot modify this field. |
| `grants` | `array(object)` | — | Ceiling on what the app may reach. See below. App-scoped callers cannot modify this field. |

The doctype `display_name` template is `"{{ name }}"`, so an app's projection row is labelled by its own `name` value.

### `grants` item shape

Each entry is an object with two properties:

| Property | Type | Required | Notes |
|---|---|---|---|
| `target` | `string` | yes | Concrete doctype path the grant covers, e.g. `crm.Contact`. Bare doctype names and the global `*.*` wildcard are not accepted; the domain wildcard `domain.*` is refused at authoring time (`422`, code `wildcard_target` — see below). |
| `actions` | `array(object)` | yes | Action declarations. Each object is `{name, required}` — see below. |

Each element of `actions` is an object with:

| Property | Type | Required | Notes |
|---|---|---|---|
| `name` | `string` | yes | Action name. Permitted: `read`, `create`, `update`, `delete`, `write`, or a named action declared on the target doctype. `write` is an alias expanded to `{create, update}` at parse time by `Grant.from_json`. Declaring `write` alongside `create` or `update` — or repeating an action — is refused at authoring time (`422`, code `action_conflict`): the alias already covers both, so the second declaration would be silently dropped. |
| `required` | `boolean` | no | Defaults to `false`. A `true` value means a role that lacks this action is rejected for the app (see `GrantResolver.role_usable?`). A `false` value means the action is included in the effective scope only when the role grants it; its absence never rejects the role. |

The `target` field is a plain `string`, not a `reference`. Grant targets are doctype paths, not document references — the `{domain}.{Doctype}.{id}` qualified-reference contract does not apply. This mirrors `core.Domain.grants[].doctype`.

Grants are stored verbatim. The `write` alias is **not** pre-expanded in storage: a grant with `{name: "write", required: true}` round-trips through the document API as that same object. `write` is a resolver-side concern (see `Grant.from_json`).

### Authoring gate (`App::GrantsAuthoring`)

`Document::Create` and `Document::Update` run `App::GrantsAuthoring.validate` on every `app.App` write (the doctype-keyed branch, like the `core.DomainGrant` gate). Every `grants` entry must parse as a `Grant` (`422`, code `schema`), name a **concrete** target (the wildcard form `domain.*` is refused, `422`, code `wildcard_target`, naming the target), and declare a valid action vocabulary: each action is `read`/`create`/`update`/`delete`/`write` or a named action declared on the target doctype (`422`, code `action_vocabulary`), and no two declarations cover the same action after `write` expansion (`422`, code `action_conflict`). An application names the doctypes it uses, one entry each, so the setup-time usability check and the runtime enforcer agree entry by entry, carve-outs included. The structural shape (array of objects, required `target`/`actions`) is validated by the doctype definition's field validation before the gate runs.

### Usability is except-aware

`GrantResolver.role_covers_action?` disqualifies a role permission line whose `except` carve-out covers a concrete grant target: a line `read *.* except core.SystemSettings` does not grant read on `core.SystemSettings` — not at this gate, and not at enforcement (`Permission#matches_path?` refuses carved-out targets). The prefix rule matches enforcement's `matches_except?` (an entry on `core.DocType` also carves `core.DocType.Comment`). An admin-like role (`*.*` with no `except`) satisfies every concrete grant. A domain-wide line qualifies the same way any concrete line does — reach overlap — unless its carve-out subtracts the grant target. Row-level `scope` never takes part: the grant asks for action coverage, and the app inherits the service account's row scope. A wildcard grant target keeps the lenient at-least-one reading — content that reaches the resolver without the gate (import) still resolves instead of crashing.

Grant coverage follows the route shape. Flat routes (`/Api/:domain/:doctype`) check the bare doctype path. Sidecar routes keep the host-scoped rule: a host grant implies the sidecar operation. For every nested document operation, the app needs the action grant at **every level** of the composition path, or a domain-wide grant. This applies to read, list, create, update, delete, and named actions. A grant target on the parent does not cover the child level. `Document::RelationResolver` proves parent links; `EnforcerSupport.dispatch_action` owns the grant rule. The role must also carry a permission line at every level (see [`rbac.md`](rbac.md) → Enforcement rules). A full-path role line alone is refused.

An app credential reads the definitions (and domain rows) its effective scope reaches: a grant on a doctype implies read on the definition it describes — the same B-86 rule the metadata gate applies to roles. The pinned role's breadth never widens the answer, and a `core.DocType` grant entry is unnecessary (see [`rbac.md`](rbac.md) → Definition and domain visibility). Apps that render enum labels or colours from a definition call the discovery endpoint, which carries the definitions the app may see (see [Discovery](#discovery)).

---

## Lifecycle hooks

`data/seeds/app.App/script.lua` defines a `create(ctx)` hook, an `update(ctx)` hook, and a `deploy` named-action export.

The `create` hook enforces the app-scoped guard (see Quirks) and assigns a ULID to `client_id`:

```lua
function export.create(ctx)
  guard_app_scoped_create(ctx)
  ctx.root.client_id = util.ulid()
  validate_host(ctx, ctx.root.host)
end
```

`util.ulid()` is the platform's Lua-exposed ULID generator (Crystal-backed, see `Util::ScriptHelpers.ulid`). Each call produces a fresh, time-sortable 26-character Crockford Base32 ULID.

Because `client_id` is `read_only`, callers cannot supply or modify it; the hook is the only writer. A caller that attempts to set `client_id` is rejected at validation time with a `read_only` error (422), before the hook ever runs.

The `update` hook enforces `slug` immutability, the app-scoped guard (see Quirks), and `host` validation:

```lua
if ctx.patch and ctx.actor and ctx.actor.app_id then
  for _, field in ipairs({
    "grants", "service_role_id", "service_account_id",
    "redirect_uris", "allowed_origins", "host", "active_deployment",
    "status", "client_type", "no_asset", "assistant_enabled",
    "assistant_prompt", "owner_id", "compatible_roles",
  }) do
    if ctx.patch[field] ~= nil then
      ctx.error(field .. " cannot be modified by an app-scoped caller")
    end
  end
end
```

The `create` hook uses the same protected-field list. Because `ctx.root` reaches the create hook after defaults are applied, the hook accepts only the default value of a defaulted protected field (`status`, `client_type`, `no_asset`, `assistant_enabled`) and rejects any other supplied value. The Crystal raw-key guard is the primary check for creates: it sees the raw body before defaults and rejects an explicit `null` too.

`ctx.actor.app_id` is present only when the caller is app-scoped (a service account acting for an app, through an app-owned API key or an OAuth app token) — see [`lua-engine.md`](lua-engine.md) → ctx.actor. Session callers carry no `app_id` and keep full edit rights.

Both hooks validate the optional `host` field with the same rule:

- **Shape.** A bare lowercase hostname — no scheme, no port, no path, no wildcard characters, max 253 characters. The deployment target supplies the port at serve time; a stored host never carries one. Checked by `util.valid_hostname` (`Util::ScriptHelpers.valid_hostname?`), because Lua patterns cannot express the rule.
- **Reserved hosts.** The value must not name a host Facet itself answers at. The reserved set comes from config (`host`, `base_url`, `artifact_base_url`) plus the loopback literals (`127.0.0.1`, `::1`) through `util.facet_hosts` (`Util::ScriptHelpers.facet_hosts`); the port strip before the comparison is defensive only — the shape rule already refuses a port. The host must also not match a configured `app_hosting.domains` wildcard template unless the exact hostname is listed in that entry's `exceptions` (checked by `util.app_host_reserved` → `Util::ScriptHelpers.app_host_reserved?` → `Facet::App::Address::Config#custom_host_reserved?`). The automatic slug-derived host keeps its name.

The dispatcher's reserved-host fall-through is the defence-in-depth backstop; the hook is the operator-facing error surface.

Both hooks validate the optional `redirect_uris` array with the same rule:

- **Shape.** Every entry is an absolute `http(s)` URI with no fragment, no userinfo, and no query. Scheme rule: https on any host, http on a loopback host only — the native-app loopback carve-out (RFC 8252): the CLI and desktop clients sign in through a local listener without running a TLS stack, and http on loopback never leaves the machine. Checked per entry by `util.valid_redirect_uri` (`Util::RedirectUri.valid_shape?` — the parse is not expressible in Lua patterns).
- **Wildcard.** The only permitted wildcard is a `*` port, and only on an `http` loopback host (`localhost`, any `*.localhost` subdomain, `127.0.0.1`, `::1`) — RFC 8252 §7.3: the OS assigns the local listener's port, so a native client cannot pin it. A `*` anywhere else — scheme, host, path — is rejected.

Request time matches a presented URI exactly, except that a `*`-port entry matches any port; a registered path pins the presented path, an entry without a path matches any. See `OAuth::RedirectUri.match?`.

Both hooks validate the optional `allowed_origins` array with two rules:

- **Shape.** Each entry is a bare origin (`scheme://host[:port]`) with no path, userinfo, query, fragment, or wildcard. The scheme follows the host: https on any host, http on a loopback host only. Checked by `util.valid_origin` (`App::OriginPolicy.valid_origin?`).
- **Ownership.** The origin's scheme, host, and port must match the app's custom `host` (`https`, no port), one of its registered `redirect_uris` (matching port; a `*` loopback redirect port owns any port), or an automatic origin derived from `app_hosting.domains` (unless `no_asset`, port included). A loopback origin is owned only when one of those rules is loopback; it is not accepted for every app. Checked by `util.origin_owned` (`App::OriginPolicy.owned?`) against the merged state. The check runs on every update, so a change to `host`, `redirect_uris`, or `no_asset` that would leave a stored origin unowned is refused unless the same patch updates `allowed_origins`. `OAuth::OriginCache` and `OAuth::Authorize` apply the same predicate and skip unowned stored entries.

Both hooks enforce the headless coherence rule on the merged state: a `no_asset` app cannot carry a `host` — it is never a deploy target, so nothing would ever be served.

The `deploy` named-action export exists only to satisfy `ScriptValidator` (every declared action needs a matching export):

```lua
function export.deploy(ctx, args)
end
```

The deploy mutation is not a document action — the multipart deploy route creates the `app.Deployment` document itself and runs no Lua. Declaring the action in `definition.actions` is what makes `deploy` addressable as an RBAC permission and grant action.

---

## RBAC

App registration uses the standard RBAC model plus one named action:

| Action | Gate site | Notes |
|---|---|---|
| `update` | app document routes (create, edit, key mgmt) | standard model |
| `delete` | delete route | standard model |
| `deploy` | deploy route (`POST /Api/app/:id/deploy`) | named action declared on `app.App`; scope follows the update rules (a scoped permission passes only when the target row satisfies the named scope's `where`) |

| Role | Permissions | Create/Update/Delete apps | Read apps | Deploy apps |
|---|---|---|---|---|
| `admin` (seeded) | `*` on `*.*` | yes | yes | yes |
| `editor` (seeded) | `create`/`update`/`delete`/`read` on `*.*` | yes | yes | **no** |
| `viewer` (seeded) | `read` on `*.*` | no | yes | no |

No dedicated `manage_apps` action exists in this phase. A future phase may introduce one if a stricter "super-user only" gate becomes necessary; the brief's "super-user only in this phase" requirement is fulfilled by the standard model because no production role outside `admin`/`editor` carries create/update/delete on `*.*`.

Read access to `app.App` is unrestricted for any role with `read` on `*.*`, because the registration list and grant policy are non-secret material.

---

## Seeding

The `app` domain row is added to `data/seeds/core.Domain/documents.yml`:

```yaml
- id: app
  content:
    color: "#7B1FA2"
```

The `app.App` doctype definition and script are seeded from `data/seeds/app.App/` by `Facet::Doctype::Seed.seed` during `db_reset` (the corpus is embedded into the binary at compile time — see [`doctype-system.md`](doctype-system.md)). The seed runner is idempotent.

The seed runner runs in two passes: pass one registers every definition, pass two seeds every directory's `documents.yml` through the real document pipeline (`Document::Create` — validation, lifecycle hooks, display names). Pass two hoists `iam.Roles` ahead of the alphabetical order — roles are the common reference target of seed documents. A seed document that already exists (same projection id) is skipped, never duplicated.

`data/seeds/app.App/documents.yml` seeds the first-party CLI registration:

- id `facet-cli` (fixed, like `iam.Roles.admin`), `slug` `facet-cli`, `name` `Facet CLI`
- `client_type: public` (authorization code + PKCE through the consent screen), `status: active`
- `no_launcher: true` and `no_asset: true` — the registration is headless: never a dashboard card, never a deploy target, no host
- `redirect_uris` — the loopback port patterns `http://localhost:*`, `http://127.0.0.1:*`, `http://[::1]:*`; the CLI binds an ephemeral local port
- no `service_role_id`, no `service_account_id` — the CLI signs in through OAuth, the elected role comes from the consent screen, and the effective reach is grant ∩ elected role. The role must allow deploying applications (all, or a narrower scope)
- grants: `read`/`write`/`delete`/`deploy` on `app.App` (all required) and `read` on `app.Deployment` (required) — the ceiling

`data/seeds/iam.Roles/documents.yml` seeds `admin`/`editor`/`viewer` plus the scoped roles. Every seeded role references only `core.*` doctypes, which the seed runner registers in pass one.

The `production_editor` role lives in the `iam` fixture bundle (`data/fixtures/iam.facet-domain/`), not in the seeds. Its permissions carry `$mine` scopes on `production.*` doctypes. At seed time those doctypes are not registered, and `RBAC::Validator.validate_permissions` rejects a scope alias whose target doctype is unregistered — a seeded `production_editor` would fail the pipeline. The same rejection runs on bundled role rows through the import authoring gate (B-277, see [`portable-domains.md`](portable-domains.md)). Every import chain therefore lands the `production` bundle before the `iam` bundle: `scripts/import-fixtures` encodes the order, and the e2e backend entrypoint (`e2e/docker/backend-entrypoint.sh`) imports the same baseline chain (CRM, production, iam) after `seed:dev`.

For specs, the per-example TRUNCATE in `spec_helper.cr` wipes `projections` (and therefore the seeded `core.DocType`, `core.Domain`, and `app.App` rows). The `seed_app_doctypes(db)` helper in `spec/support/app_helper.cr` restores the definitions, and `seed_facet_cli_app(db)` in the same file seeds the `facet-cli` app document through the same create pipeline (hook-assigned `client_id` included).

---

## Quirks

### Empty `grants` array round-trips as an empty Hash

When the `create` lifecycle hook runs, `ctx.root` is passed through the Lua VM and back to Crystal. An empty Lua table `{}` is ambiguous (no integer keys), so an empty `grants: []` survives the round-trip as `grants: {}`. Behaviour is equivalent for downstream iteration (both have `size == 0`). Consumers that branch on `JSON::Any#as_a` must check `raw.is_a?(Array)` first, or call `as_h` on the empty case. This quirk applies to any `array` field on a doctype whose Lua `create` hook round-trips the root table.

### `unique` enforcement

The `unique: true` constraint on `FieldDefinition` is enforced by both `Document::Create` and `Document::Update` through the shared `Document::UniqueConstraint` checker, which queries `projections` for an existing non-deleted row of the same doctype with the same value.

- **Create** checks every unique field on the submitted document (`Document::Create.check_unique_constraints`).
- **Update** checks only the unique fields whose value changed in this update, against the merged document, and excludes the target document's own row — so keeping an existing value is always allowed. The check runs on the post-merge state, before the Lua update hook.

Null and absent values are not constrained, and non-scalar (object/array) values do not participate.

### `slug` immutability

`slug` is declared `unique: true` and described as "Immutable after creation", but the schema cannot express "set once at create, never sent via PATCH" — that is a runtime lifecycle concern. It is enforced by the `update` Lua hook on `app.App`, which rejects any patch that includes a `slug` key (regardless of value). The hook reads `ctx.patch` (the partial PATCH body) rather than `ctx.root` (the merged state, which would always agree with the patch for an overwritten field). Mirrors the create-time `read_only` semantic on `client_id`, scoped to PATCH only so create can still write the initial value.

### App-scoped callers cannot edit security-sensitive fields or other app rows

An app-scoped caller (an app's service account — `ctx.actor.app_id` present) holds `create` and/or `update` on `app.App`, so the standard model alone would let it create or PATCH an app document and widen `grants`, swap `service_role_id`, change its origin or host, or repoint `active_deployment` — a privilege-escalation path. The guard rejects any create body or update patch that carries `grants`, `service_role_id`, `service_account_id`, `redirect_uris`, `allowed_origins`, `host`, `active_deployment`, `status`, `client_type`, `no_asset`, `assistant_enabled`, `assistant_prompt`, `owner_id`, or `compatible_roles` when the caller is app-scoped.

`App::FieldGuard` checks the raw create body and update patch keys in Crystal before validation, so an explicit JSON `null` cannot bypass the rule. The Lua `create` and `update` hooks carry the same field list as direct-script defence. The `create` hook sees post-default values, so it accepts only the default value of a defaulted protected field; the Crystal raw-key check remains the primary guard.

An app-scoped caller is also bound to its own app row (`auth_context.app_id` is the `app.App` projection id). `App::FieldGuard.validate_ownership` refuses with `403` when an app-scoped caller deploys, updates, or rolls back an `app.App` row whose id differs from its `app_id`. Operators (session callers, no `app_id`) and system writes are not bound and keep full access.

`Audit::Rollback` and restore persist a snapshot without `Document::Update` or its Lua hook, so the rollback transition runs `validate_ownership` and `App::FieldGuard.validate_change` before either document or cluster rollback writes. An app-scoped caller is refused with `403` for another app row and with `422` when any protected field differs on its own row. The rollback transition then still runs the field-visibility gate for every caller, so a plain-account role cannot restore a field its visible tags do not allow.

---

## Grant resolution engine (Phase 2)

`RBAC::GrantResolver` is the pure, I/O-free intersection of an `app.App` grant set with an `ActiveRole`. It exposes two functions; neither touches the database, the doctype definition store, or the scope expander.

### `GrantResolver.role_usable?(app, role) : Bool`

Strict-ALL across required grant actions. Returns `true` if and only if, for every `Grant::Action` flagged `required: true` on every grant entry on the app, a role permission line whose reach overlaps the grant target grants the action. One missing required action ⇒ `false`. Optional actions never reject.

The `write` alias is expanded by `Grant.from_json` into `create` + `update` declarations: a required `write` is satisfied only when the role grants **both** `create` and `update` on a covered doctype. A role's `*` action (`Permission::WILDCARD_ACTION`) is treated as covering any concrete grant action.

### `GrantResolver.resolve(app, role) : EffectiveScope`

The granular intersection. For each grant entry:

1. Finds every role `Permission` whose reach overlaps the grant's reach (`Grant#intersects_reach?`). A `domain.*` grant collects role permissions across the whole domain — concrete `domain.X` lines and the domain-wide bare-domain line (`{"on": "domain"}`) alike; a `domain.Doctype` grant also matches a role permission on a descendant path (`crm.Contact.Comment`) or an ancestor path (bare `crm`, or `crm.Contact` vs grant `crm.Contact.Comment`) — a domain-wide line reaches every doctype in its domain, so it backs a concrete grant target. A role permission on `*.*` (admin) matches every grant target — the admin role reaches every doctype, and the grant is strictly a ceiling.
2. Groups the matching permissions by their resolved entry coordinates (`GrantResolver.entry_coordinates`). Concrete role permissions at or below the grant target group on the role permission's `(domain, path)`. A wildcard role permission (`*.*` or `domain.*`) or an ancestor of the grant target (a domain-wide bare-domain line included) collapses onto the grant's de-wildcarded target — the entry's `(domain, path)` is the grant's, not `*` or the domain root.
3. For each group, computes the covered actions: each declared grant action name (post `write` expansion) is included when at least one matching permission grants it. Optional actions the role does not cover simply do not appear in the entry's `actions` set; they never cause the entry to be dropped.
4. Emits the entry unless its covered actions set is empty (the role covers the doctype but none of the granted actions).

### `EffectiveScope::Entry`

Each entry pairs the concrete (de-wildcarded) `(domain, path)` with:

- `actions : Set(String)` — the concrete action names (post `write` expansion) the role permits.
- `permissions : Array(Permission)` — the matching role permissions, verbatim. **Scope aliases are preserved as-is.** Resource scope (`$<named_scope>`, `$<context_set>` references inside the named scope's `where`) is **not** intersected with the grant — the grant narrows the set of `(domain, path, action)` the token may attempt at all; it never widens or relaxes a row-level filter. The Phase 3 service-layer enforcer will run scope predicates exactly as today.

### Scope pass-through invariant

A role whose permission carries `scope: ["$mine"]` surfaces that scope alias unchanged on the matching `EffectiveScope::Entry#permissions`. The grant resolver does **not** call `ScopeExpander`, `ContextResolver`, or the doctype definition store. The role's scope predicates survive into the app token unchanged.

### Wildcards, before intersection

Wildcards **expand before intersection**. A grant with `target: "crm.*"` does not emit a wildcard entry — it emits one entry per concrete `crm.X` doctype the role actually holds a permission on. If the role has no permission on any `crm.*` doctype, the wildcard grant produces no entries. The actions it declared become unreachable through this token; if any were `required`, `role_usable?` already returned `false` and the token would not be issued.

The global `*.*` wildcard is **not** accepted as a grant target (`Grant.from_json` raises `ArgumentError`). A grant always names a concrete domain; the admin role reaches everything via its own `*.*` permission, and the grant is strictly a ceiling.

---

## Layer-1 enforcement (Phase 3)

Phase 3 wires the resolved `EffectiveScope` into every document service so that an app-scoped identity is correctly constrained everywhere a `(domain, doctype, action)` operation runs. No transport, no OAuth, no token issuance is involved in this phase — an app-scoped `AuthContext` is constructed by hand from a real role and a resolved `EffectiveScope`.

### `AuthContext#app_grant`

`RBAC::AuthContext` carries an optional `app_grant : EffectiveScope?`. Existing tokens (`AuthContext.system`, `AuthContext.authenticated`, `AuthContext.denied`) all default `app_grant` to `nil` — every non-app request is unaffected, and the pre-check is a single nil test in that case.

A new factory constructs an app-bound principal:

```crystal
role = ActiveRole.from_projection_content(role_projection.content)
app = AppScope.from_content(app_id, app_projection.content)
grant = GrantResolver.resolve(app, role)
ctx = AuthContext.app_scoped(account_id, role, grant)
```

The constructor enforces that a `Principal::System` never carries an app grant — internal callers (migrations, projection triggers, replication, the AI assistant) are never app-scoped.

### `AuthContext#app_grant_permits?(action, domain, path) : Bool`

Pure, I/O-free pre-check consulted by both enforcers before the role's own `can?` query. Contract:

- **No app grant attached** (`app_grant.nil?`) — passes immediately. The role's own `can?` continues to gate the operation exactly as before. Cost: a single nil test.
- **Present but empty `EffectiveScope`** — fail-closed denial. A usable role (i.e. one that satisfies every required action) never produces an empty scope, so this guards against a present-but-unresolvable grant reaching a service.
- **Present and non-empty** — this primitive accepts an entry whose concrete `(domain, path)` is a prefix of the target path and whose `actions` set includes the action. Sidecars use this host-prefix rule. Document children do not rely on this primitive alone: `EnforcerSupport.dispatch_action` also requires the action at every bare level, or a domain-wide grant.

The queried path depends on the route shape. A flat route checks the bare doctype path. A sidecar operation uses the host path. Every nested document operation checks the action at every level through `EnforcerSupport.dispatch_action`. A parent-only grant does not cover the child. The grant ceiling alone does not authorize the operation: the role must carry a permission line at every level (see [`rbac.md`](rbac.md) → Enforcement rules).

Resource scope aliases on the role's `Permission`s are **not consulted here**. The role's scope predicates survive into the app token unchanged and continue to apply via the existing `ScopeExpander` / `ContextResolver` machinery. The grant narrows which `(domain, path, action)` may be attempted at all; it never widens or relaxes a row-level filter.

### Where the pre-check runs

Every read and write enforcer entry point runs the pre-check **after** the `system?` bypass and **before** the role's `can?` query:

| Enforcer entry point | Action queried |
| --- | --- |
| `ReadEnforcer.authorized?` (single document read) | `"read"` |
| `ReadEnforcer.read_denied?` (single-read class gate, the nested parent gate class check, the sidecar host gate, the audit document-history gate, and the aggregate no-field answer) | `"read"` |
| `ReadEnforcer.parent_authorized?` (nested child route parent gate) | `"read"` |
| `ReadEnforcer.list_denied?` (list / aggregate / export class gate) | `"read"` |
| `ReadEnforcer.list_where_clauses` (composed fan-out surfaces: `Document::Backrefs`, `Document::Resolve`, `Artifact::Refs`, the audit child feed) | `"read"` (denial returns `1=0` — one unreadable doctype narrows to nothing instead of failing the whole response) |
| `WriteEnforcer.authorize_create` | `"create"` |
| `WriteEnforcer.authorize_update` | `"update"` |
| `WriteEnforcer.authorize_delete` | `"delete"` |
| `WriteEnforcer.authorize_action` (named action) | the named action's name (e.g. `"promote"`) |

`Websocket::SubscriptionResolver` inherits enforcement automatically by virtue of resolving through `RBAC::ReadEnforcer.authorized?` — no further wiring is needed.

One route-level rule sits outside this table. The global audit list (`GET|QUERY /Api/Audit`) has no concrete `(domain, path)` to check. It denies every app-scoped identity with `403` — see [Structural safety](#structural-safety).

### Fail-closed behaviour

A `Real` principal with a present-but-empty `EffectiveScope` is denied on every operation with 403: single-document reads, list and aggregate queries, export, and create / update / delete / action all answer the same class-level denial. The 403 says the caller holds no permission for the resource class; it never says whether a specific document exists.

### Structural safety

The pre-check lives on `AuthContext#app_grant_permits?`, so the only way an app-scoped identity reaches a document service is via the `AuthContext` struct, and the struct is the only carrier of the grant. The constructor's `Principal::System` guard ensures no internal system-tier caller can carry an app grant — internal bypass paths (`migrations`, `projection triggers`, `replication apply`) are by construction outside Phase 3's reach.

The audit surfaces apply the grant too. The global audit list (`Audit::List` with no `doc_id`) denies every app-scoped identity with `403` before the role check. No grant can cover that view. A grant always names one concrete domain. `Grant.from_json` rejects the `*.*` target. A domain filter does not lift the denial. The rows of one domain include doctypes the grant does not name, so their mutation `arguments` would leak. Document history (`doc_id` present) checks the target doctype through `ReadEnforcer.read_denied?` and `ReadEnforcer.authorized?`. History inside the grant reach answers rows. History outside answers the class-level `403` or the non-disclosing `404`. [`Audit::Rollback`] routes through `WriteEnforcer.authorize_update` (or `authorize_restore` for a restore), so the grant constrains every rollback write.

### Why grants live in document content

Carried over from Phase 1. A grant is policy, not secret material: it lives in the document so its changes are audited, RBAC-checked on edit, and WebSocket-invalidated. When confidential clients arrive in a later phase, `client_secret_hash` is the thing that goes in a side table — secret material must never enter an append-only log that cannot be erased.

---

## Dashboard launcher

`IAM::AppLauncher.launcher_apps(db, role_name) : Array(AppSummary)` is the read-side consumer of the grant resolution engine that powers the dashboard's Applications widget. It returns every `app.App` registration the dashboard may show, each flagged with whether the active role can actually use it. Two conditions decide whether an app appears at all:

1. **Enabled** — `status == "active"`. A `draft` app exists but is not launchable; a `disabled` app suppresses issuance and API access. Key issuance itself does not check the status, so a key issued while the app is still in `draft` authenticates only after the app becomes `active` — until then every request answers the uniform `401`, and the server log carries the reason (`app-owned API key refused: app status is draft, expected active`).
2. **Visible by design** — `no_launcher: true` removes the card (a headless registration is reached through its client). Client type does not filter: a `confidential` app signs in through the consent screen like a `public` app, so it gets a card too.

Each returned card carries `usable: Bool` — the `GrantResolver.role_usable?` verdict (the role covers every `required` grant action across every grant entry). A card with `usable: false` still renders in the dashboard, muted and non-interactive, with a notice telling the member their role does not meet the app's requirements — a silent hide left the member no way to see the app existed or to ask for access. The `compatible_roles` field on `app.App` is metadata only and is **not** consulted by the launcher — see [Fields](#fields). Effective permission is always grant ∩ role.

The launcher returns only the public, non-secret fields a dashboard card needs: `id`, `slug`, `display_name`, `description`, `usable`. `client_id`, `redirect_uris`, `allowed_origins`, and `grants` are intentionally absent.

The HTTP route is `GET /Api/iam/apps` (AuthHandler-protected, session-gated). See [`iam.md`](iam.md) → HTTP Routes.

**Source file:** `src/iam/app_launcher.cr`

---

## Discovery

`GET /Api/iam/apps/:slug/discovery` (AuthHandler-protected) answers one app's whole data cross-section in one payload: the effective permission manifest (grant ∩ role), the app's declared grants with their per-role activity, and every doctype definition the effective scope reaches. An agent reads it once to learn what the app serves; the app itself calls it at run time with its own slug. The definition set matches what the app credential itself resolves from `core.DocType` and `core.Domain` (see [`rbac.md`](rbac.md) → Definition and domain visibility).

**Source files:** `src/app/discovery.cr` (builder), `src/app/discovery_cache.cr` (cache), `src/iam/routes.cr` (route), `src/doctype/schema_json.cr` (shared schema serializer).

### Gate and status rule

The caller resolves in two ways:

- **User credential** (session or user API key): the role is `?role=` when present — it must be one the account holds and must resolve to a live projection, else `422 {"error": "Role not assigned"}` — otherwise the credential's active role. The app loads by slug with the launcher's active-only rule (`find_active_by_slug`): unknown slug, `draft`, or `disabled` answers `404`.
- **App-scoped credential** (app token or app-owned API key): `?role=` is refused with `422`; the slug must name the credential's own app, else `404`; the role is the credential's pinned one.

After the role resolves, the standard engine gates: `GrantResolver.role_usable?` false → `404`, an empty resolved effective scope → `404` (the same fail-closed rule `AuthHandler` applies at token time). Every refusal is the one non-disclosing `404` — the body names nothing.

| Status | When |
|---|---|
| `401` | Missing or invalid credential (AuthHandler) |
| `404` | Unknown slug, app not `active`, the role cannot open the app, empty effective scope, or an app-scoped caller asking for another app |
| `422` | `?role=` on an app-scoped caller; `?role=` not assigned to the account or not resolvable |

### Payload

```json
{
  "app":  { "id": "…", "slug": "crm-mobile", "display_name": "CRM Mobile", "description": "…" },
  "role": "iam.Roles.sales",
  "permissions": { "crm.Contact": ["read", "update"] },
  "scopes":     { "crm.Contact": { "read": [], "update": ["mine"] } },
  "grants": [
    { "target": "crm.Contact", "actions": [
      { "name": "read",   "required": true,  "active": true },
      { "name": "update", "required": false, "active": false }
    ] }
  ],
  "doctypes": {
    "crm.Contact": {
      "description": "…",
      "fields":   { "…": "MCP get_schema shape, invisible fields removed" },
      "actions":  { "…": "granted named actions only" },
      "children": {}, "member_of": null, "sidecars": {}, "scopes": {}
    }
  }
}
```

- `permissions` / `scopes` — `IAM::Helpers.build_effective_manifest` output, byte-identical to `/Api/iam/me` for an app token of the same app and role.
- `grants` — the app's declared grant targets and actions. `required` comes from the app content; `active` is true when the effective scope permits the action at the target point. This tells the agent which optional features are off for this role.
- `doctypes` — keyed by the qualified `domain.Doctype` id; field and action shapes are the MCP `get_schema` shapes, cut to the role's `visible_tags` and the granted named actions. A domain-wide grant expands to every live definition of the domain. Wildcard and concrete entries use the same reachability rule. A flat child call needs the action on the child and read access on every ancestor, in both the app grant and the role. Nested child create keeps the per-level action rule. A parent-only grant does not list the child. A carve-out subtracts at the level it names. Scope aliases stay aliases (`["mine"]`), never resolved to rows.

The payload never carries `client_id`, `redirect_uris`, `allowed_origins`, or any secret. Cross-section, not installation: a doctype the effective scope does not reach does not appear.

### Build-time and run-time equivalence

The payload is a pure function of `(app content, role content, definitions)` — every input, including the field mask and the action filter, depends only on those three. For the same role, an agent's build-time answer (user credential) and the app's run-time answer (app credential) are byte-identical. Scope aliases stay aliases, so the answer never depends on the caller's rows.

### Caching

`App::DiscoveryCache` holds a process-wide map `(app_id, role_id) → Entry{body, etag, usable, generation, built_at}`. `body` is the serialized JSON — serialize once, serve the bytes. A refused caller (`usable == false`) is cached too, so a repeated `404` does not rebuild. The bound is apps × roles entries, so no LRU is needed.

Invalidation follows the invalidate-only contract (`Util::CacheFreshness`):

| Source | Effect |
|---|---|
| `Event::Subscriber::AppCache` (`fanout:app.App:*`) | Evicts that app's entries |
| `Event::Subscriber::RoleCache` (`fanout:iam.Roles:*`) | Evicts that role's entries |
| `Event::Subscriber::DoctypeCache` (`fanout:core.DocType:*`, `fanout:core.Domain:*`) | Bumps a global generation — a definition change or a domain publish can change any entry, and a domain-wildcard grant gains new doctypes |

Reads past `cache.staleness_ttl_s` rebuild even without a fanout, which bounds the worst case when a Pub/Sub message is missed.

HTTP revalidation: the `ETag` is a strong SHA-256 of the body, computed once at build time and stored in the entry. `Cache-Control: private, no-cache` (the answer depends on the credential) plus `Vary: Authorization, Cookie`; a matching `If-None-Match` answers `304` with no body. **Gate before ETag:** the full gate above runs before the comparison, so a caller whose role lost access gets `404`, never `304`.

### Clients

- SDK: `facet.discovery(slug, { role? })` — see [`doc/packages/sdk.md`](../packages/sdk.md).
- CLI: `facet-cli discover [--app <slug>] [--role <id>] [--out <file>]` — see [`doc/packages/cli.md`](../packages/cli.md). `--out` writes the payload with the ETag at the top level; on `304` the file stays unchanged.

---

## Backend apps — service account + API key

A `confidential` app has a backend component and can also act as a machine caller. The service identity authenticates with `Authorization: Bearer fct_…`, where the key is a row in the existing `api_keys` table tagged with the app id. The key authenticates the app's **service account** — an `iam.Account` with `service_account: true`, `status: "active"`, and exactly one role (the app's `service_role_id`, pinned both in `roles` and as `default_role`). Effective reach is grant ∩ pinned role — the same `app_scoped` contract an interactive app gets, re-resolved per request.

Key issuance is keyed on `client_type`: `App::ApiKeys.issue` refuses a non-`confidential` app (422 "App is not a backend app"). The first-party CLI registration is `public` and holds no service identity — the CLI signs in through OAuth, and the elected role comes from the consent screen.

Backend app keys are issued and rotated on the app's **Settings** tab (`/Configure/apps/:slug/settings`), not on the setup wizard alone. The key section appears as soon as the client type is `confidential` — flipping an existing app on that tab reveals it without a reload — and the same tab owns the `service_role_id` the key needs.

There is no parallel key subsystem: no new table, no new token format, no second verify path. `api_keys.app_id` (part of migration `0010_api_keys.sql`, `NULL` for self-service keys) is the only storage addition, and keys never enter the event log — the established credential precedent.

App-scoped credentials (an app token or an app-owned API key) cannot use the self-service `/Api/iam/keys` routes and answer `403` there. A self-service key row has no `app_id`, so it would receive the full role instead of the caller's app-grant intersection and escape the app grant. Key management stays a plain-account surface (browser session or self-service key).

**Standalone service accounts.** An operator also creates service accounts that belong to no app — `POST /Api/iam/service-accounts` (see [`iam.md`](iam.md) → `Facet::IAM::ServiceAccounts`). The operator key routes under `/Api/iam/accounts/:id/keys` refuse an app-linked service account with `422`: an app's service account gets its key only through `POST /Api/app/:id/api-key`. The app rules are unchanged: the app service account holds exactly one role (`service_role_id`, pinned in `roles` and `default_role`) and the app holds one active key at a time.

### Provisioning (`App::ServiceAccounts`)

`ServiceAccounts.ensure(db, app_id, slug, display_name, role_id)` is idempotent: it returns the linked `service_account_id` when live, otherwise it provisions the account (email `app-<slug>@<domain>` — for example `app-brw-stock-sync@service-acct.facet` — where `<domain>` is the `iam.service_accounts.email_domain` system setting, default `service-acct.facet`, read through `IAM::Policy.service_account_email_domain`) and writes the `service_account_id` back-link on the app document, all in the caller's transaction. The `app-` local-part prefix is reserved for app-owned accounts: a standalone service account id cannot start with it. Created with the system principal, the same precedent as OIDC JIT provisioning — the operator's authorization happened at the route, and no role grants `iam.Account` creation on behalf of an app.

### Key lifecycle (`App::ApiKeys`)

| Route | Service | Behaviour |
|---|---|---|
| `POST /Api/app/:id/api-key` | `ApiKeys.issue` | Provisions the service account, re-pins its role, revokes any active key, issues the new row (`account_id` = service account, `role_id` = `service_role_id`, `name` = `"app:<slug>"`, `app_id` = the app's projection id) — one transaction. Issuing with an active key present is a **rotation**; one active key per app is route-level policy. The app's `service_role_id` must carry the `api` connectivity channel — issuance refuses with 422 otherwise (the service account authenticates as exactly that role, so a browser-only role cannot hold a key). The issuing caller's authority is re-checked (`RBAC::RoleAuthority.authorize_app_service_identity`): a caller may not issue a key for a service identity above its own reach, even one an admin pinned earlier (`403`). Returns `{id, key, display_prefix, service_account_id, role_id}`; `key` is the raw token, shown exactly once. |
| `GET /Api/app/:id/api-key` | `ApiKeys.active_key` | `{active: true, id, display_prefix, role_id, created_at, last_used_at}` or `{active: false}`. Never secret material. |
| `DELETE /Api/app/:id/api-key` | `ApiKeys.revoke` | Soft-revokes the active key. Idempotent (`{revoked: bool}`). |

In all three routes, `:id` is the app's projection id (the `app.App` document id), not the slug. A slug answers `404` with the hint `App not found — use the app's projection id, not its slug`.

After the connectivity gate, issuance re-checks the caller's authority and runs two grant ∩ role gates. The authority re-check answers `403` (`Role authority refused this write`): the pinned role's level must not exceed the issuing caller's level, and every grant line must be implied by the caller's role — a caller cannot mint a key for a service identity above its own reach. The two grant ∩ role gates answer `422` with the remedy named — the operator learns the problem at issuance, not at the first bare 401 (the request path fails closed):

- **Empty intersection** — the app declares grants but no role permission line reaches any grant target, so the key would resolve no effective scope and fail closed at every request. The message names the qualifying line forms (a domain-wide line, or the concrete target repeated on the role).
- **Missing required actions** — the intersection is non-empty but the role does not cover every required grant action (grant `write` expands to `create` + `update`; a role line `create` alone does not satisfy the pair). The message names the missing actions (`update on fin.Note`) — the same gap `GrantResolver.missing_required_actions` reports at runtime. Optional actions never refuse.

Both gates run only when both sides exist — an app with no grants, or a role with no permission lines, has no intersection to check.

All three routes are **operator-session only**: a real principal that authenticated through neither the API-key nor the app-token channel (`403` otherwise — a key can never mint or revoke itself), CSRF-checked, and gated by the standard model (`update` on `app.App` for the mutations, `read` for the status). The routes are registered in `src/app/routes.cr` before the REST catch-all.

### Diagnosis: every route 401s with a valid key

An app-owned key fails closed with the generic `401` when the pinned service role no longer covers every **required** grant action — grant `write` means role lines `create` **and** `update` (or one `*` line); a role line `create` alone does not satisfy the pair (`GrantResolver.role_usable?` runs before every request's scope resolution). The response body names nothing — anti-enumeration: a leaked key must learn nothing about role state.

Issuance refuses this pairing up front (see the gates above), so a live 401 loop means the pairing drifted after the key was issued — the app's grants widened, or the service role's permission lines were narrowed — or the key predates the issuance gate. The server-side signal replaces the body's silence: the auth handler logs one WARN line naming the role id, the app id, the key id, and the missing actions (`GrantResolver.missing_required_actions`, e.g. `update on fin.Invoice`), and tags the span with `auth.refused = role_unusable`. An operator who sees "every route 401s" reads the log line, then either widens the service role's permission lines or narrows the app's grants (re-issuing the key is unnecessary — the resolver re-reads the live documents per request). The same WARN fires for the defense-in-depth branch (usable role, empty resolved scope) with `auth.refused = empty_scope`.

---

## Per-app assistant

An app can offer its users an AI assistant scoped to the app. Two content fields turn it on and tune it: `assistant_enabled` (default `false`) and `assistant_prompt` (optional app-specific instructions). The app's admin edits both on the app's settings tab; the settings save path is the standard PATCH, gated by `update` on `app.App`. Both client types may enable the flag — a `confidential` app signs in through the consent screen like a `public` app, so its browser hosts the chat.

A conversation of the reserved `app` kind is created through `POST /Api/assistant/app/conversations` (`App::Routes`, `src/assistant/app/routes.cr`). The route chain is CSRF → authentication (`401`) → `App::Gate` → create; the body carries `language` only, and every denial answers as clean JSON before any SSE headers. `App::Gate` (`src/assistant/app/gate.cr`) reads the app projection live — the same read the grant resolution runs — and refuses with `403` when the app is absent, `assistant_enabled` is off, the caller carries no `app_id` (a main-app session user), the caller's token names a different app, or the active role's connectivity excludes the `assistant` channel. The stream route re-runs the gate per message, so a channel flip or a role change applies on the next message.

The conversation context (`{"kind": "app", "created_by", "app_id"}`) is built server-side from the authenticated caller — never from the body. The toolset is the full shared registry minus `ping` (`App::Registrar`); every tool call inherits the caller's app token, so the app's grant ceiling bounds each write — the boundary guarantee. The prompt assembly order is the static body, `## Session context` (app name, role, UTC date, boundary line), `## Language`, `## App instructions` (the `assistant_prompt` field), `## Custom instructions`. All baked once at creation.

The create surface is POST-only. A `GET` on the same path has no route, and the generic document-read route (`GET /Api/:domain/:doctype/:id`) captures the path as `domain=assistant`, `doctype=app`, `id=conversations` — so the answer follows the caller's read grants: `403 Forbidden` for a caller with no read grant on `assistant.app` (the anonymous fallback included), `404 "Document conversations not found"` for a grant holder (the row does not exist). The status is grant-dependent, not a method-dispatch answer.

Host applications embed the chat through the `@facetapp/chat` package — see [`packages/chat.md`](../packages/chat.md).

---

## Deployment serving

Facet serves an app's static build at its automatic address, its optional custom host, or both. The build is **data, not config**: an `app.App` document carries `host`, `slug`, `no_asset`, and `active_deployment`, and the dispatcher resolves hosts from live document state, so a new app goes live without a restart or a config change. Every active app that is not `no_asset` gets an automatic host derived from its slug under `app_hosting.domains`; `host` adds an optional second hostname. An app without any host is never dispatched.

`host` is edited on the app's Settings tab or with a plain `PATCH app.App` — any caller holding `update` on `app.App`; the create and update hooks validate every channel the same way (shape, reserved hosts, uniqueness, the `no_asset` coherence rule). Clearing the field is a `null` patch value (JSON Merge Patch removal). The setup wizard collects no host, the Overview surface shows the primary address read-only, and the deploy flow writes `active_deployment`, never `host`. DNS records and TLS certificates stay the deployment stack's responsibility — Facet serves through the operator's reverse proxy (nginx or Caddy); the HostAsk endpoint below exists only for Caddy `on_demand_tls` setups.

### Automatic app addresses (`app_hosting.domains`)

`app_hosting` is an optional top-level config section. Its `domains` list holds wildcard origin templates:

```yaml
app_hosting:
  domains:
    - "https://*.app-facet.domains.tld"
    - url: "https://*-app.example.tld"
      exceptions:
        - "custom-app.example.tld"
```

Each entry is a URL string or a mapping with `url` and optional `exceptions`. The host template has exactly one `*` inside a subdomain label — not the final label. The app slug replaces `*`: `medtech` becomes `medtech.app-facet.domains.tld` or `medtech-app.example.tld`. The scheme and optional port stay in the derived origin. Rules at load (`Facet::App::Address.parse_config`):

- The scheme is `https`, unless the host is a loopback host (`http` is accepted there for local development).
- The URL has no path, query, or fragment.
- A port, when present, is 1–65535.
- The template forms a valid hostname when `*` is replaced by `a`.
- Every exception is a bare lowercase hostname that matches the template. An exception hostname stays out of the automatic set and is allowed as a custom `host`.
- A template must not match any Facet host (`host`, `base_url`, `artifact_base_url`, loopback literals, `backend`); load fails when it does.

The backend resolves automatic hosts and origins from the live `app.App` projections. An active app that is not `no_asset` binds its derived hosts in `App::Hosting::HostCache` and its derived origins in `OAuth::OriginCache`. A host or origin claimed by two different apps is dropped from the cache with one warning log line — fail closed. OAuth authorization adds the derived origins to `redirect_uris` (with no path, so any callback path matches) and to `allowed_origins`; non-active and `no_asset` apps get none. `GET /Api/iam/me` returns the parsed templates in `app_hosting`, so the frontend shows the same addresses.

### The `app.Deployment` doctype

One deployment document per uploaded build (seeded from `data/seeds/app.Deployment/`). Fields:

| Field | Type | Required | Notes |
|---|---|---|---|
| `app_id` | `reference` to `app.App` | yes | Injected by the deploy route from the URL; a caller value is overwritten. Operators `eq`. |
| `revision` | `integer` | yes | Max + 1 per app, computed by the deploy route. Marked `read_only` — the route is its only writer. |
| `note` | `string` | no | Human label, e.g. "fix login bug". |
| `spa` | `boolean` | no | Defaults to `true`: unknown request paths fall back to `index.html` for page loads (Fetch Metadata navigation, or no header); asset fetches get a 404. |
| `files` | `array(object)` | yes | One entry per file: `{path, file}`. `path` is the URL path relative to the app root; `file` is the artifact id. |

### The deploy route (`src/app/deploy.cr`)

`POST /Api/app/:id/deploy` is a multipart create: the `$content` part carries the deployment JSON, one part per file named `files[<i>].file`. `Artifact::Multipart.parse` + `upload_files` spool, decide the mime (file-name extension first for deploy files, magic bytes as fallback), upload, substitute artifact ids, and write owner rows inside the create transaction — a failed file rolls the whole deploy back.

The route accepts `activate: true` (query string or `$content`) and flips `active_deployment` on the app inside the same transaction: one request is one atomic deploy. Rollback = activate an older deployment (a plain `PATCH app.App`). The response is `{id, revision, activated, served, files}`. `served` is false when the deploy does not activate and the app has no active deployment; the response then carries a `hint` that names `activate=true` and the `PATCH app.App` remedy, because the app host answers 404 until a deployment is activated.

One gate for every caller — "your grant ∩ role carries `deploy` on `app.App`":

```crystal
RBAC::WriteEnforcer.authorize_action(db, "app", "App", app_id, "deploy", ctx)
```

| Caller | Credential | Check |
|---|---|---|
| Dashboard operator | session cookie | CSRF header + `deploy` on `app.App` (standard model) |
| CLI / automation | `Authorization: Bearer fct_…` or an OAuth app token | no CSRF; `deploy` must sit in grant ∩ role (Layer-1 pre-check + standard model); the target app id must equal the caller's `app_id` |

`WriteEnforcer.authorize_action` follows the named-action rules: a scoped permission only passes when the target row satisfies the scope's `where`, and an app-scoped caller additionally needs the action inside its grant ceiling (the `AuthContext#app_grant` pre-check inside the enforcer). An app-scoped caller deploys only its own app row: `App::FieldGuard.validate_ownership` returns `403` when `:id` differs from `auth_context.app_id`. Operators and system callers are not bound. Key liveness (including the active-app gate) ran in `AuthHandler`; the route never re-verifies the token shape.

After the gate, the route refuses an app whose `status` is not `active` (422) and an app marked `no_asset` (422 — a headless registration is not a deploy target; see [Fields](#fields)).

The route writes `app_id` itself from the URL path and passes it as a trusted reference field (`trusted_reference_fields`), so the create's reference check resolves that row under system authority. A caller holding `deploy` on `app.App` therefore deploys without a separate `read app.App` grant — the gate on that exact row already ran.

Behaviour notes:

- A role without `deploy` (e.g. the seeded `editor`) can no longer deploy. The dashboard deploy button disappears for that role until the roles fixtures are revamped.
- An OAuth app token is no longer refused. Its auth context carries the account's active role, and the same `deploy` gate applies. Uniform by design.
- An app that deploys **itself** needs `deploy` in its grants and its service role — the old "self-deploy needs no grants" contract is gone. No legacy data exists; this is a clean break.

The mutation goes through `Document::Create` (`skip_authorization` — the route's own gate ran; `allow_system_writes` — `revision` is read-only), so event sourcing, WebSocket invalidation, and audit attribution hold: the actioner is the operator account or the service account, and `meta.app` carries the app id.

The `files[].path` values are validated against a safe-path rule: no leading `/`, no `..`, no empty segment, valid UTF-8, max 1024 characters. Every entry must carry an artifact id from this request's file parts (caller-supplied `file` values are stripped before upload).

### Host dispatch (`src/app/hosting.cr`)

`App::Hosting::Handler` is a Kemal handler registered before every other handler in `HTTP::Server.routes`. Dispatch order is fixed:

1. **Facet's own hosts win.** If the request hostname equals the configured `host`, `base_url`, or `artifact_base_url` host, or a loopback literal (`127.0.0.1`, `::1` — internal SSR fetches and probes reach the backend by IP), the request falls through to the main router untouched — before any app lookup.
2. **Exact-match lookup.** The request hostname (lowercased, port stripped by Crystal) is matched against the app's custom `host` field and the automatic hosts derived from its slug under `app_hosting.domains` — a literal compare, never a suffix match. A stored host is a bare hostname; the deployment target supplies the port at serve time. A host claimed by two different apps is absent from the cache. Miss → 404. The hint names why: an address under a configured `app_hosting.domains` wildcard says no active app answers there; any other host says it is neither a Facet host nor a configured app domain. Browser navigations (`Accept: text/html`) get a small HTML page; API clients get JSON.
3. **Resolve and serve.** app (live, `status == "active"`) → `active_deployment` → files map → artifact bytes. A path or resolution miss answers 404 with the same HTML/JSON negotiation, without naming which step failed.

The `spa` flag scopes the shell fallback to page loads: on a path miss, a navigation request (`Sec-Fetch-Mode: navigate` for top level, `nested-navigate` for an iframe, or no Fetch Metadata header at all — old browsers and command-line tools) gets `index.html`, while an asset fetch (`cors`, `no-cors`, `same-origin`, `websocket`) gets a bare 404. A missing asset must never come back as 200 HTML: with `nosniff` the browser reports a MIME failure instead of a missing file, and the real cause — the path is not in the deployment's `files` map — stays hidden.

Host resolution is cached in `App::Hosting::HostCache` (host → app_id), an invalidate-only cache in the `OAuth::OriginCache` pattern: `Event::Subscriber::AppCache` marks it stale on every `app.App` mutation, and the next request rebuilds it from the DB. The rebuild binds each active deployable app's custom host and derived automatic hosts; duplicate claims are removed and logged. No restart is needed when an app sets or moves its host or slug. A fanout lost during a Redis outage is bounded by `cache.staleness_ttl_s` — reads past the bound rebuild without a fanout (see `doc/backend/replication.md` → `Event::Subscriber::DoctypeCache` → staleness bound).

Serving headers: `Content-Type` from the stored `mime_type` (decided at upload time — file-name extension for deploy files, magic bytes otherwise), `X-Content-Type-Options: nosniff`, and a two-tier cache policy: the app shell — `index.html`, the root document and every navigation fallback hit — serves `public, no-cache` (browsers revalidate before reuse, so a deploy is visible on the next navigation instead of up to a max-age later), every other asset serves the conservative `public, max-age=300` ("path contains a content hash" is not a contract the deploy surface enforces). No restrictive CSP and no `Content-Disposition`: this is the app's own site.

**Serving is not the grant layer.** A published build is public by design: any visitor who can reach the app's host gets the bytes. The app pointer is the authorization, not a password — owner rows are still written at upload time, but serving never walks ACLs, so the hot path stays two indexed reads plus one store read. Anonymous calls to the app host answer `200`; the app answers nothing about who is asking.

Public serving is a supported shape, not a gap. The auth posture is the app's own decision, and both extremes are intended: an app that needs authenticated access enforces it itself (its API calls carry tokens and the API's RBAC answers 401; the app's client redirects to login), and an app that faces the public — a job board with anonymous read over active postings, for example — serves its content to any visitor. The serving layer never inserts an auth wall in front of a build. An organization that wants its app private hosts it where only its people can reach — inside the VPN, or behind a network gate — because the serving layer offers no per-app login wall.

What public serving exposes is the app's **frontend source**: the shipped HTML, JavaScript, and CSS. That source can hint at the backend schema (field names a form posts, endpoints it calls), never at data — the data sits behind the API's RBAC. Treat a deployed build as readable by anyone who can resolve the host.

Cookie isolation does not come from config: Facet's session cookies are host-only (no `Domain` attribute), so Facet and an app never share a cookie surface. The reserved-host check keeps an app from being served *at* Facet's origin, where those cookies live. Automatic addresses use `app_hosting.domains`: one wildcard template provides one DNS record and one certificate, and the cache still dispatches only to live apps whose slug or custom host matches.

### On-demand TLS ask endpoint (`src/app/host_ask.cr`)

`App::HostAsk` serves `GET /Edge/HostAsk?domain=<name>` — the Caddy On-Demand TLS permission endpoint (`on_demand_tls { ask … }`). Caddy's catch-all site block issues certificates at the first TLS handshake for an unknown SNI name; before it issues, it calls this route and reads the status: `200` approves (internal CA on local names, ACME on public ones), any other status denies — the handshake fails with a TLS error and an unapproved host never produces an HTTP request. The wire contract is Caddy-fixed: the queried name rides the `domain` query parameter, and 2xx means approve.

Approval logic: the name is normalized (`Util::ScriptHelpers.normalize_host` — lowercase, scheme/port stripped, one trailing dot stripped), rejected when it is a reserved Facet host (`Util::ScriptHelpers.facet_hosts` — configured hosts, loopback literals, the `backend` service name; the main vhost has an explicit site block and never triggers on-demand, the guard is defence in depth), then resolved through `App::Hosting::HostCache.app_for_host` — the same in-memory, event-invalidated cache host dispatch uses, so an unknown-host handshake storm costs no per-request database read. Public route (`AuthHandler::PUBLIC_ROUTES`, GET); no body, no cookies, one query parameter, no state change. Spec: `spec/http/app_hosting_spec.cr` → "HostAsk endpoint".

### Verification and the request path

`IAM::ApiKey.verify` gains one check for app-owned rows: the named `app.App` projection must be live and `status == "active"` (mirroring the OAuth branch's app gate). `Verified` carries `app_id` + the app's content. `AuthHandler.build_api_key_auth_context` branches on `verified.app_id`: app-owned keys run the exact `build_app_auth_context` sequence (`AppScope.from_content`, `role_usable?`, `resolve`, fail-closed on empty) and build `AuthContext.app_scoped` — so `mutations.app` attribution and audit work unchanged, with the service-account `actioner_id` telling "the backend app did it". The `api_key_id` rides on the context (a request authenticates through exactly one channel): the mutation is stamped on the `app_api_key` channel with both `app` and `api_key` set, so "which key wrote this" is answerable for backend automation too. It also lands on the span: `auth.type = "api_key"`, `api_key = <id>`, `app = <app_id>`. Plain self-service keys behave exactly as before (`api_key` channel, no `app`).

One guard protects the attribution from the ambient browser session: an Authorization header that is present but fails to parse (an empty bearer token — the shape a client sends when the key variable is unset — a raw token without a scheme, an unknown scheme) fails closed with 401. The `auth_token` cookie never rescues a broken explicit credential; the cookie fallback serves only a request that presents no credential at all. Without the guard, an app-key request sent from a browser-session context (the dashboard origin always ships its cookie) would inherit the human's session and write audit rows attributed to the human — machine writes masquerading as a person. The header-wins precedence and the fail-closed rule are pinned at the attribution level in `spec/app/api_keys_spec.cr`.

The developer contract is the standard REST surface: `Authorization: Bearer fct_…`, same error shapes, same filtering grammar as [`rbac.md`](rbac.md). Effective permissions = grant ∩ pinned role.

**Source files:** `src/app/service_accounts.cr`, `src/app/api_keys.cr`, `src/app/routes.cr`; specs in `spec/app/api_keys_spec.cr`.

---

## OAuth authorization code + PKCE (Phase 4)

Phase 4 puts the resolved `EffectiveScope` behind a transport: an app can obtain an ES256 JWT (`typ: "app"`) by running the standard OAuth 2.0 Authorization Code + PKCE flow against `/OAuth/...`. The full surface (endpoints, claims, DPoP token binding, security properties, CORS, origin cache, app cache subscriber) is documented in [`oauth.md`](oauth.md) — a browser app must present DPoP proofs on every API call, so read its [DPoP section](oauth.md#dpop-sender-constrained-tokens-rfc-9449) before writing the sign-in client. What this section adds is the Phase 3 ↔ Phase 4 contract:

- The token endpoint re-runs `GrantResolver.role_usable?` and `GrantResolver.resolve` against the **live** `app.App` projection at token time, not the one seen at authorize time. A grant narrowed between authorize (≤60s earlier) and the token exchange yields `invalid_grant` and the code is single-use-consumed.
- The app JWT carries the elected role name in `role` (a real `iam.Roles.name`, unmodified). There is no "compounded role" and no role synthesis — exactly one role is active per app session, and the account elects it on the consent screen.
- The consent screen is **always** displayed. An account may hold several roles in Facet, and signing into an app explicitly elects one. There is no consent store and no "silent consent because you consented before" path.
- `AuthHandler` branches on JWT `typ: "app"`. On every protected API request it revalidates the live account (active) and role assignment through `IAM::LivePrincipal`, reloads `app.App` (gates on `status == "active"`), re-resolves the grant, and constructs `AuthContext.app_scoped`. The grant is never cached on the token — it is re-resolved from live `app.App` content so a grant change applies on the next request without re-issuing the token.
- The endpoints live under `/OAuth/...`, not `/oauth/...`. Facet is **not** a general OAuth provider for arbitrary third parties; the endpoints serve Facet-registered apps only.

---

## Audit and observability (Phase 6)

Phase 6 makes every app-scoped activity attributable so an admin can answer three questions from the audit log and traces alone: what has this app done, on whose behalf, under which role. The attribution has four parts.

### 1. Mutation attribution (`mutations.app`)

Every mutation made through an app-scoped `AuthContext` records the `app.App` projection id in the typed provenance columns next to the `channel` stamp:

```
channel = "oauth_app", app = "01J0ABCD...", cause_kind = "action",
cause_name = "hire", cause_event = "hired", cause_trace = "01J..."
```

`Mutation::Client` accepts a `provenance : Provenance` parameter on every public method (`create` / `update` / `delete` / `snapshot_mutation`), built once per service call via `Provenance.from(auth_context)`. The channel is `oauth_app` for an app token and `app_api_key` for an app-owned static key — the latter carries both `app` and `api_key`, so "which key wrote this" is answerable for backend automation too. The document services derive the provenance from their `auth_context`:

- `Document::Create` (`create_from_parsed`, `create_document`, `create_domain_instance`)
- `Document::Update` (`call`)
- `Document::Delete` (`call`, `execute_cascade_delete`)
- `Document::Action`
- `Doctype::Create`, `Doctype::Update`
- `Audit::Rollback` (the rollback snapshot)

The `mutations.app` column is the only store of the app id on a mutation; the projection row does not carry it.

### 2. `Audit::List` app filter

`Audit::List::MutationRecord` carries the `app : String?` field, read directly from the `mutations.app` column. Two filters are exposed:

| Filter key | Operator | Target | Notes |
|---|---|---|---|
| `app__eq` | `=` | `mutations.app` | Returns only the mutations made through the named app |
| `app__ne` | `IS DISTINCT FROM` | `mutations.app` | Returns only mutations not made through the named app (includes `app IS NULL` rows) |

Because `app` is a typed column on `mutations`, `Audit::List.field_for_filter` passes the filter field through unchanged. The filter is documentary on the HTTP route — clients pass `app__eq=<app_id>` in the query string to scope a global audit query to one app.

### 3. `iam.LoginEvent` app attribution + new event types

`iam.LoginEvent` gained an optional `app : string` field (the `app.App` projection id). `IAM::Helpers.write_login_event` writes the field on every event: `nil` for ordinary browser-session events, the app id for app-attributed events. An admin filters the audit log with `content->>'app' != ''` to see only app activity.

The event enum gained four app-session event types:

| Event type | Written by | Reason |
|---|---|---|
| `consent_granted` | `OAuth::Authorize.issue_code` | An account confirmed the consent screen and elected a role for an app |
| `app_refresh` | — | Historical name, no writer. A successful refresh runs on a clock, so its rows would flood the log, and retention compaction never frees them (a LoginEvent document holds a single mutation). The backend log (`facet.oauth.refresh`) carries the per-refresh trace; the enum keeps the name for historical rows |
| `refresh_failed` | `OAuth::Refresh` at the 7 live-state revalidation failure sites | Refresh refused: account gone, role unassigned, role gone, app gone, app not `active`, role no longer usable, effective scope empty. The session is killed and the event is written before the raise |
| `layer1_denied` | `IAM::Helpers.write_layer1_denial` (called from the document services) | An app-scoped identity was refused at the Layer-1 grant pre-check. The event is written fail-silent so audit never breaks a refused request. The `details` field carries `"<action> on <domain>.<doctype> refused by app grant"` |

`refresh_reuse` retains its prior meaning; on app refresh paths it now carries the app id in `app` rather than only in the `details` string.

### 4. OpenTelemetry span attributes

The `app` id, the elected `role`, and the `sid` (app session id) are attached to the current OpenTelemetry span inside `HTTP::AuthHandler.build_app_auth_context` before the grant is re-resolved. This puts app attribution on the root `http.server.request` span for every protected API call made with an app token — no separate trace query is needed to find the app behind a request.

`Mutation::Client` also sets `span["app"] = app` on every `mutation.client.*` span when the mutation is app-attributed.

### Scope of attribution (what is NOT app-attributed)

Two scoping decisions keep the audit log honest.

**System-tier maintenance operations are not app-attributed.** `Document::Migrate`, `Document::Copy`, and lazy-migration snapshot markers do not carry `app` even when the work was triggered by an app-scoped read. Migration normalizes storage format and copy publishes a domain; the work is the system acting on its own data, not the app acting on the account's data. The mutation `meta` is silent on `app` in these paths and the OTel span does not set the `app` attribute.

**Layer-1 denials are logged on every primary surface that refuses.** A class-level read denial answers 403 on the flat lists, the aggregates, the single-document reads, and the export, and each refusal logs through `IAM::Helpers.write_layer1_denial` — the same path every write gate uses, so the read side logs with the same parity as the write side. The `1=0` narrowing survives only on the composed fan-out surfaces (`Document::Backrefs`, `Document::Resolve`, `Artifact::Refs`, the audit child feed), where one unreadable doctype must narrow to nothing instead of failing the whole response; that narrowing is silent and stays unlogged. The denial is logged on every write path (`Create` / `Update` / `Delete` / `Action`) too. `Audit::List` and `Audit::Rollback` do not log their refusals. The global audit list denies every app-scoped identity with `403` before the role check. No grant can reach that view. A grant always names one concrete domain. `Grant.from_json` rejects the `*.*` target. Document history and rollback enforce the grant at concrete doctype coordinates. Their refusals stay unlogged too. The enforcers refuse, and these two services write no `layer1_denied` event on any path.

### `AuthContext.app_id`

`RBAC::AuthContext` gained an `app_id : String?` field. It carries the id of the app the JWT named, distinct from `app_grant` (the resolved policy ceiling). The constructor enforces a pairing invariant: `app_id` and `app_grant` are both present or both `nil`. The two fields travel together because the grant's provenance is the app token — one is authentication data, the other is policy derived from it. `AuthHandler.build_app_auth_context` constructs the context via `AuthContext.app_scoped(account_id, role, grant, app_id)`.

Document services read `auth_context.app_id` to thread the app id into `Mutation::Client` and into `IAM::Helpers.write_layer1_denial` / `write_login_event`. No service reads `app_grant` for the id; the grant is policy, not provenance.
