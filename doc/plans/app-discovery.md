# Plan — App discovery endpoint (the app's data cross-section)

Status: **ready for implementation. Decisions D1–D6 are settled (§3).
Phase 4 needs user validation before code.** Verified against the tree
on 2026-12-05 (`master` @ `3b5ee9b`, after the 0.2.6 release). This plan
extends [`../backend/app-system.md`](../backend/app-system.md) (grants,
grant resolution, launcher) and [`../backend/iam.md`](../backend/iam.md)
(`/Api/iam/*` routes).

Follow the main loop in [`AGENTS.md`](../../AGENTS.md). Use ASD-STE100
Simplified Technical English in docs and comments. Do not commit to
`master`.

---

## 1. Summary

An agent that builds a custom app must know the data structure that the
app can use: the doctypes, their fields, their actions, and the rights
that the app gets. Today, the agent cannot get this cross-section without
MCP:

- `GET /Api/iam/me` returns grant ∩ role only for an app credential (an
  app token or an app-owned API key). The agent usually holds a
  **user** credential (the CLI `connect` key), so `/Api/iam/me` returns
  the whole role.
- `GET /Api/core/DocType` with a user credential returns the definitions
  that the **role** reaches (`RBAC::MetadataGate` reads
  `active_role.permissions`). The app grant does not bound it.
- `app-system.md` tells app authors to hardcode enum labels, or to grant
  `read core.DocType` to the app.

This plan adds **one discovery endpoint**:

```
GET /Api/iam/apps/:slug/discovery[?role=<role id>]
```

The endpoint returns the app's cross-section: the effective manifest
(grant ∩ role) and the doctype definitions that this cross-section
reaches, nothing more. A caller that can open the app can call the
endpoint. The caller does not need `read` on `app.App`.

The same builder serves the agent at build time (user credential) and
the app at run time (app credential). For the same role, the two answers
are identical.

## 2. Current state

| Concern | Today | Where |
|---|---|---|
| Grant ∩ role resolution | `RBAC::GrantResolver.resolve(app_scope, active_role) : EffectiveScope` — pure function, used by OAuth token / refresh / authorize and import/export | `src/rbac/grant_resolver.cr`, `src/rbac/app_scope.cr` |
| "Can this role open the app" | `GrantResolver.role_usable?(app_scope, active_role)` — the role covers every `required` grant action | `src/rbac/grant_resolver.cr` L43 |
| Launcher | `IAM::AppLauncher.launcher_apps(db, role_name)` reads `app.App` rows with a system read (no `app.App` read right needed), keeps `status == 'active'`, flags `usable` | `src/iam/app_launcher.cr`, route `GET /Api/iam/apps` in `src/iam/routes.cr` L189 |
| Effective manifest | `IAM::Helpers.build_effective_manifest(EffectiveScope)` → `{permissions, scopes}` | `src/iam/helpers.cr` L314 |
| App-scoped `/Api/iam/me` | `me_manifest` uses `AuthContext#app_grant` when present | `src/iam/routes.cr` L324 |
| Definition serializer | MCP `get_schema` builds fields, actions (typed args), children, `member_of`, sidecars, named scopes — **private** to `AgentTools::Discover`, no field mask | `src/agent_tools/discover.cr` L133–L290 |
| Definition lookup | `Doctype::DefinitionStore.fetch(db, "domain.Doctype")` | `src/doctype/definition_store.cr` L190 |
| Field visibility | `RBAC::FieldVisibility.field_visible?(field_def, visible_tags)`; wildcard tag `*` sees all | `src/rbac/field_visibility.cr` L151 |
| Role content lookup | `IAM::Helpers.find_role_content(db, role_name)` → `ActiveRole.from_projection_content` | `src/iam/helpers.cr` L154, `src/rbac/active_role.cr` |
| Metadata read gate | `MetadataGate` — ceiling = grant holds `read core.DocType`; reach = **role** lines, not grant | `src/rbac/metadata_gate.cr` |

## 3. Decisions (settled)

- **D1 — Gate = the launcher predicate.** Access to discovery is
  `role_usable?(app_scope, role)`. No `read` on `app.App` is necessary.
  If the role can open the app, the role can discover the app.
- **D2 — No draft handling.** There is no "build domain and app at the
  same time" flow on a live instance. That flow uses dev mode and the
  directory watcher. The domain builder assistant creates and publishes
  domains; the app is built later, against published domains. Discovery
  applies the launcher's status rule: `status == "active"` only.
  `no_launcher` does **not** filter (a headless app is discoverable).
- **D3 — Role query.** `?role=<id>` selects which role to resolve
  against. The role must be in the caller's assigned roles
  (`available_roles`). Without `?role=`, the endpoint uses the active
  role.
- **D4 — Non-disclosing 404.** An unknown slug, a non-active app, and an
  app that the role cannot open all answer the same `404`. A role must
  not enumerate apps that it cannot use. (The launcher already shows the
  card with `usable: false`, so the existence is not secret. The 404 only
  keeps the discovery payload closed.)
- **D5 — App-scoped callers see only their own app.** For an app token
  or an app-owned API key, `:slug` must be the credential's own app,
  else `404`. The endpoint uses `AuthContext#app_grant` directly (it is
  already resolved per request). `?role=` is refused with `422` for these
  callers (the role is pinned by the credential).
- **D6 — Cross-section, not installation.** The payload contains only
  the doctypes that the effective scope reaches. Inside each definition:
  fields that the role cannot see are removed (`visible_tags`), and named
  actions are filtered to the actions that the effective scope grants.

## 4. Contract

### Request

```
GET /Api/iam/apps/:slug/discovery
GET /Api/iam/apps/:slug/discovery?role=iam.Roles.sales
```

AuthHandler-protected. Accepts a browser session, a user API key
(`fct_…`), an app token, and an app-owned API key.

### Algorithm

1. `require_account`. Read the role:
   - App-scoped caller: if `?role=` is present → `422`. Load the app by
     the credential's `app_id`; if its `slug != :slug` → `404`. Use
     `auth_context.app_grant` as the effective scope. Go to step 4.
   - Other caller: role = `?role=` if present, else the active role
     (`require_role`). If `?role=` is not in the account's assigned
     roles, or the role does not resolve (missing, disabled) → `422`
     `{"error": "Role not assigned"}`.
2. Load the app by slug with a system read (same SQL shape as
   `AppLauncher`: `domain = 'app' AND doc_type = 'App' AND
   deleted_at IS NULL AND content->>'status' = 'active'`, plus
   `content->>'slug' = $1`). No row → `404`.
3. `app_scope = AppScope.from_content(id, content)`;
   `role_usable?(app_scope, active_role)` false → `404`.
   `effective = GrantResolver.resolve(app_scope, active_role)`. Empty
   effective scope → `404` (same fail-closed rule as `AuthHandler`).
4. Build the payload with `App::Discovery.build(db, effective,
   active_role, app_scope)` (§5).

### Response `200`

```json
{
  "app":  { "id": "…", "slug": "crm-mobile", "display_name": "CRM Mobile", "description": "…" },
  "role": "iam.Roles.sales",
  "permissions": { "crm.Contact": ["read", "update"], "crm.Deal": ["read"] },
  "scopes":      { "crm.Contact": { "read": [], "update": ["mine"] } },
  "grants": [
    { "target": "crm.Contact", "actions": [
      { "name": "read",   "required": true,  "active": true },
      { "name": "update", "required": true,  "active": true },
      { "name": "delete", "required": false, "active": false }
    ] }
  ],
  "doctypes": {
    "crm.Contact": {
      "description": "…",
      "fields":   { "…": "same shape as MCP get_schema, invisible fields removed" },
      "actions":  { "…": "granted named actions only" },
      "children": [], "member_of": null, "sidecars": {}, "scopes": {}
    }
  }
}
```

- `permissions` / `scopes`: the output of `build_effective_manifest`,
  byte-identical to `/Api/iam/me` for an app-scoped caller of the same
  app and role.
- `grants`: the app's declared grant targets and actions. `required`
  comes from the app content; `active` is true when the action is in the
  effective scope. This tells the agent which optional features are off
  for this role. Do **not** add `client_id`, `redirect_uris`,
  `allowed_origins`, or any secret.
- `doctypes`: keyed by the qualified `domain.Doctype` id; field and
  action shapes are the MCP `get_schema` shapes.

### Errors

| Status | When |
|---|---|
| `401` | Missing or invalid credential (AuthHandler) |
| `404` | Unknown slug, app not `active`, role cannot open the app, empty effective scope, or app-scoped caller asks for another app |
| `422` | `?role=` on an app-scoped caller; `?role=` not assigned to the account or not resolvable |

## 5. Implementation

### Phase 1 — Shared schema serializer

1. Move the definition serialization out of `AgentTools::Discover`
   (`fields_json`, `field_json`, `set_optional_field_constraints`,
   `actions_json`, `children_json`, `sidecars_json`, `scopes_json`) into
   a public module, for example `Doctype::SchemaJson` in
   `src/doctype/schema_json.cr`.
2. Add two optional filters to the entry point:
   `SchemaJson.build(definition, field_filter : Proc(FieldDefinition,
   Bool)? = nil, action_filter : Proc(String, Bool)? = nil)`.
   The field filter must also apply to nested fields (use the same walk
   that `FieldVisibility` uses for nested content; read
   `mask_nested` first).
3. `get_schema` calls `SchemaJson.build(definition)` with no filters.
   MCP output must not change: the existing MCP specs must pass
   unchanged.

### Phase 2 — Discovery builder and route

1. `src/app/discovery.cr` — `App::Discovery.build(db, effective :
   RBAC::EffectiveScope, role : RBAC::ActiveRole, app_scope :
   RBAC::AppScope?) : JSON::Any`.
   - `permissions` / `scopes` from `IAM::Helpers.build_effective_manifest(effective)`.
   - Doctype set from `effective.entries`:
     - concrete entry `domain` + `path` → the doctype id. For a nested
       path (a child), resolve the child definition id the same way the
       nested route resolver does (read `doctype/composition.cr` first;
       do not guess the id format).
     - domain-wildcard entry (`domain.*`, the collapsed wildcard form)
       → every live definition of that domain.
     - remove keys that a carve-out (`{key}.except.{action}`) removes
       completely, the same way `build_effective_manifest` does.
   - For each doctype: `DefinitionStore.fetch`, then
     `SchemaJson.build` with
     - field filter = `role.wildcard_tags? || FieldVisibility.field_visible?(f, role.visible_tags)`,
     - action filter = the named action is in the entry's effective
       `actions` set.
   - `grants` from `app_scope` (declared targets + `required`) joined
     with the effective actions (`active`). For the app-scoped path,
     load `app_scope` from the credential's app content.
2. `src/iam/routes.cr` — register `get "/Api/iam/apps/:slug/discovery"`
   next to `/Api/iam/apps`, handler `handle_app_discovery` (§4
   algorithm). Use `Database.with_db(:read_only)`.
3. Keep the app row query in one place: extract a small
   `AppLauncher.find_active_by_slug(db, slug)` (or similar) instead of a
   second copy of the SQL.

### Phase 2b — Caching

An agent and an app call discovery often (every build step, every app
boot, every SDK reload). The payload covers **all** resources of the
app in one answer, so a client never needs one call per doctype. The
cost is on the server: the builder reads the app, the role, and N
definitions, and serializes them. Cache it on two levels.

**Cache key.** The payload is a pure function of `(app_id, role_id)`:
the gate (`role_usable?`), the effective scope, the field mask
(`visible_tags`), and the action filter all depend only on the app
content, the role content, and the definitions. Scope aliases stay
aliases (`["mine"]`), never resolved to the caller's rows. The account
is **not** part of the key. Verify this claim in code before you rely
on it; if one input depends on the account, add it to the key.

**1. Server cache — `App::DiscoveryCache`** (`src/app/discovery_cache.cr`).

- Process-wide map `(app_id, role_id) → Entry{body : String, etag :
  String, usable : Bool, generation : Int64, built_at : Time::Instant}`.
  `body` is the serialized JSON (serialize once, serve the bytes).
  `usable == false` entries are cached too, so a refused caller does not
  rebuild on every call.
- Invalidation follows the existing invalidate-only contract
  (`Util::CacheFreshness`): a fanout marks stale, the next read
  rebuilds, and reads past `cache.staleness_ttl_s` rebuild. Do **not**
  open a new `PSUBSCRIBE`. Hook the existing subscribers:
  - `Event::Subscriber::AppCache` (`fanout:app.App:*`) → evict entries of
    that app id.
  - `Event::Subscriber::RoleCache` (`fanout:iam.Roles:*`) → evict entries
    of that role id.
  - `Event::Subscriber::DoctypeCache` on `fanout:core.DocType:*` **and**
    `fanout:core.Domain:*` → bump a global generation (a definition
    change or a domain publish can change any entry, and a
    domain-wildcard grant gains new doctypes). Entries with an older
    generation are stale. Same shape as `AgentTools.mark_stale` /
    `@@generation`.
- Bound the size: at most apps × roles entries, so no LRU is needed.
  State this bound in the module header, like the other subscribers.
- Single-flight is optional. If two requests miss at once, both rebuild;
  that is acceptable. Do not add a lock unless a spec shows a problem.

**2. HTTP revalidation.**

- `ETag`: strong, computed from the body (SHA-256, hex, first 32 chars,
  quoted). Computed once at build time and stored in the entry.
- `Cache-Control: private, no-cache` — clients may store the answer but
  must revalidate. `private` because the answer depends on the
  credential. Add `Vary: Authorization, Cookie`.
- `If-None-Match` equal to the entry's ETag → `304` with no body.
- **Order is a security rule:** run the full algorithm of §4 (account,
  role assignment, app-scoped slug check, `usable`) **before** the ETag
  comparison. A caller whose role lost access gets `404`, never `304`.
  The role-assignment check for `?role=` is per account; it stays
  outside the cache and runs on every request (it is cheap: the
  account's roles are already loaded).

**3. Client cache.**

- SDK `discovery()`: keep the last body and ETag per `(slug, role)` in
  memory, send `If-None-Match`, return the stored body on `304`.
- CLI `discover --out <file>`: write `etag` at the top level of the
  file. On the next run, send it; on `304`, leave the file unchanged and
  print `unchanged`. A coding agent can run `discover` before every
  build step at almost no cost.

### Phase 3 — Clients

1. `packages/sdk/src/` — add `discovery(slug, { role? })` next to
   `me.ts`, with the response types from §4. An app at run time calls
   it with its own slug.
2. `packages/cli` — add a `discover` command:
   `pnpx @facetapp/cli discover [--app <slug>] [--role <id>] [--out <file>]`.
   Default slug = `app` from `facet.config.json`; default output = stdout
   (JSON). It uses the stored session or the project API key, like
   `whoami`. Document it in `packages/cli/README.md` → Commands. Purpose:
   a coding agent writes `facet.schema.json` and reads it as a file.

### Phase 4 — Related fix: `MetadataGate` for app callers (VALIDATE FIRST)

Present this phase to the user before code. Today an app that holds
`read core.DocType` sees every definition that the **user's role**
reaches. An admin user opens the app → the app sees the whole schema.

Proposal: when `auth_context.app_grant` is present, `MetadataGate`
computes reach from the effective scope entries (`entry.permissions`)
instead of `active_role.permissions`, and the `core.DocType` grant
entry is no longer necessary (a grant on a doctype implies read on its
definition — the B-86 rule applied to the grant). The generic-gate
union in `ReadEnforcer` must not widen the answer past the grant for an
app caller. Then update `app-system.md` L96 (remove the "hardcode or
grant `core.DocType`" advice).

This phase is independent of Phases 1–3. Discovery does not need it.

## 6. Specs

Add `spec/app/discovery_spec.cr` (use `seed_app_doctypes` /
`spec/support/app_helper.cr`, and the patterns in
`spec/iam/me_app_scope_spec.cr` and `spec/iam/app_launcher_spec.cr`).

Happy paths:

- Admin user (`*.*`, `visible_tags: ["*"]`) + app granting only
  `crm.Contact` read/update → `doctypes` holds `crm.Contact` only (not
  the whole installation).
- `permissions` / `scopes` equal `/Api/iam/me` for an app token of the
  same app and role.
- Optional action that the role lacks → `grants[…].active == false`,
  action absent from `permissions`.
- Tagged field not in `visible_tags` → field absent; nested tagged field
  → removed too.
- Named action not granted → absent from `doctypes[…].actions`.
- Domain-wildcard grant → every live doctype of that domain.
- Nested child grant → the child definition is present.
- `?role=` with a second assigned role → answer for that role.
- App-scoped caller (app token, app-owned key) with its own slug → 200,
  same payload as the user path for the same role.
- `no_launcher: true` app → discoverable.

Sad paths:

- Unknown slug → 404. `disabled` app → 404. `draft` app → 404.
- Role misses a required action → 404 (and the launcher still lists the
  app with `usable: false`).
- Carve-out removes the whole grant reach → 404 (empty scope).
- App-scoped caller with another app's slug → 404.
- App-scoped caller with `?role=` → 422.
- `?role=` not assigned → 422. `?role=` disabled role → 422.
- No credential → 401.
- The response never contains `client_id`, `redirect_uris`,
  `allowed_origins`.

Caching (Phase 2b):

- Second call with the same `(app, role)` → served from the cache (no
  definition fetch; assert with a counter or a spy on the builder).
- Two different accounts with the same role → same body, same ETag.
- `If-None-Match` with the current ETag → `304`, empty body, headers
  `ETag`, `Cache-Control: private, no-cache`, `Vary` present.
- `If-None-Match` with an old ETag → `200` with the new body.
- Role loses a required action after the cache is warm → next call is
  `404`, even with a valid `If-None-Match` (gate before ETag).
- `app.App` update (grant change) → that app's entries rebuild; other
  apps keep their entries.
- `iam.Roles` update (`visible_tags` change) → that role's entries
  rebuild; field mask follows.
- `core.DocType` update (new field) and `core.Domain` publish (new
  doctype under a domain-wildcard grant) → payload changes, ETag changes.
- Fanout missed (call the cache directly, skip the publish) → entry
  rebuilds after `cache.staleness_ttl_s` (`CacheFreshness`).
- Non-usable answer is cached: repeated `404` calls do not rebuild.

Regression: all MCP `get_schema` specs pass unchanged (Phase 1).

## 7. Docs

- `doc/backend/app-system.md` — new section "Discovery" after
  "Dashboard launcher": gate (D1), status rule (D2), payload, the
  build-time / run-time equivalence, caching (key, invalidation
  sources, ETag / `304`, gate-before-ETag rule). Update L96.
- Add `App::DiscoveryCache` to the list of invalidate-only caches in the
  `Util::CacheFreshness` header and in the subscriber headers it hooks
  (`AppCache`, `RoleCache`, `DoctypeCache`).
- `doc/backend/iam.md` — HTTP routes table: the new route.
- `doc/backend/agent-tools.md` — note that `get_schema` and discovery
  share `Doctype::SchemaJson`; MCP stays unfiltered by decision.
- `doc/backend/openapi.md` + `src/http/openapi.cr` — add a `PathSpec`
  for `/Api/iam/apps/{slug}/discovery` and extend `in_scope?` so the
  drift check covers it. (`/Api/iam/apps` is outside the v1 slice today.
  Add `/Api/iam/apps` too, or state why not.) Regenerate
  `doc/api/openapi.json` with `crystal run scripts/gen_openapi.cr`.
- `packages/cli/README.md`, SDK docs under `doc/packages/`.
- Site docs: the app-building guide must tell agents to run
  `discover` before writing app code.
- `doc/plans/README.md` — add this plan to the index; retire it into
  the docs above when done.

## 8. Done when

- [x] Phases 1, 2, 2b, 3, 4 implemented. Phase 4: definition reach for
      app callers comes from the effective scope — `MetadataGate` builds
      synthetic role-shaped lines from the entries, the role lines are not
      consulted on the metadata plane, and the `read core.DocType` grant
      entry is unnecessary.
- [x] `bin/ameba` clean; `pnpm check` clean for `packages/sdk` and
      `packages/cli`.
- [x] New specs green (31 examples in `spec/app/discovery_spec.cr`; 14
      metadata-plane examples across `spec/rbac/read_enforcer_spec.cr` and
      `spec/rbac/app_enforcement_spec.cr`); full backend suite green;
      OpenAPI drift check green.
- [x] Docs in §7 updated.
- [x] Commit on a feature branch, no tool signature in the message.
