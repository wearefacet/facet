# Role-Based Access Control (RBAC)

**Files:** `src/rbac/`, `src/rbac.cr`

Access control system for Facet documents. Uses a single active role per request; roles never merge.

## Architecture

### Core types

| Type | File | Description |
|---|---|---|
| `RBAC::Error` | `src/rbac/error.cr` | Base error type for all RBAC failures (status 403 by default) |
| `RBAC::Permission` | `src/rbac/permission.cr` | A single permission line: `{action, on, scope?, except?}` where `scope` is an array of named-scope aliases (OR semantics) and `except` is an array of concrete `domain.Doctype` paths subtracted from the `on` reach |
| `RBAC::ScopeValue` | `src/rbac/scope_value.cr` | A typed predicate value used inside a named scope's `where` (literal, `$self`, `$<context_set>`, `$null`, or `$organizational_unit`) |
| `RBAC::ScopePredicate` | `src/rbac/scope_predicate.cr` | A parsed `where` entry: bare field name + `Doctype::Operator` (from an optional `__op` suffix) + `ScopeValue`. `ScopePredicateParser` parses the map; `ScopePredicateSql` builds the SQL clause list — the single compile entry shared by the named-scope list path and `ContextResolver`, backed by `RBAC::ScopeValueResolver` and the `Util::PredicateCompiler` core |
| `RBAC::ScopeValueResolver` | `src/rbac/scope_value_resolver.cr` | Resolves a parsed scope predicate's values (stored forms, `$self` principal forms, context-set rows) into the resolved-value model `Util::PredicateCompiler` compiles |
| `RBAC::ScopeContext` | `src/rbac/scope_context.cr` | Per-request actioner attributes used by scope evaluation: the account id (backing `$self`) and the account's `organizational_unit` path (backing `$organizational_unit`) |
| `RBAC::MetadataPreload` | `src/rbac/metadata_preload.cr` | Connection-free metadata input for scope evaluation: account scope context, domain content and context sets, and doctype definitions. It performs no database reads. |
| `RBAC::ScopeExpander` | `src/rbac/scope_expander.cr` | Resolves a permission's scope alias against the target doctype definition at enforcement time |
| `RBAC::EnforcerSupport` | `src/rbac/enforcer_support.cr` | Internal support shared by both enforcers: the permission gate dispatch, the scope-input loader, and the single-row gate (`row_authorized?`) that compiles a row's scope predicates to SQL and answers the row against them |
| `RBAC::ContextSet` | `src/rbac/context_set.cr` | Named, domain-owned query that resolves a set of values |
| `RBAC::ActiveRole` | `src/rbac/active_role.cr` | The one active role for a single request |
| `RBAC::VisibleTags` | `src/rbac/visible_tags.cr` | A role's per-doctype field-tag visibility map; `tags_for(domain, path)` resolves the effective set for a doctype |
| `RBAC::AuthContext` | `src/rbac/auth_context.cr` | Bundles a `Principal` (System \| Real \| Preview) — the identity + role token threaded through every document operation |
| `RBAC::Principal` | `src/rbac/principal.cr` | Abstract struct: `System` (full bypass), `Real` (an authenticated caller with an `ActiveRole`), or `Preview` (a capability principal scoped to one draft domain — see [`draft-domains.md`](draft-domains.md#preview-mode)) |
| `RBAC::ContextResolver` | `src/rbac/context_resolver.cr` | Resolves context sets at request time with per-request memoization |
| `RBAC::AccountLoader` | `src/rbac/account_loader.cr` | Loads account role IDs from projections (trusted bypass) |
| `RBAC::ReadEnforcer` | `src/rbac/read_enforcer.cr` | Enforces RBAC on read operations (single, list, and nested-child parent gate); read masking delegates to the shared field-visibility walker. `authorized?` accepts `include_deleted:` for tombstone-visibility checks |
| `RBAC::WriteEnforcer` | `src/rbac/write_enforcer.cr` | Enforces RBAC on write operations (create, update, delete, action) and owns the invisible-field write/change guards (`authorize_field_writes`, `authorize_field_changes`). Update, delete, and action gates accept `include_deleted:` for tombstone visibility. `authorize_restore` and `authorize_delete_tombstone` are convenience wrappers for restore paths. `Document::Access` uses the `include_deleted:` forms to select `410` responses |
| `RBAC::RoleAuthority` | `src/rbac/role_authority.cr` | Caller-authority boundary for the IAM doctypes (`iam.Account`, `iam.Roles`, `iam.RoleTemplate`) and the `app.App` service identity: caller level, target protection, assignment and role-power rules |
| `RBAC::TemplateMerge` | `src/rbac/template_merge.cr` | Pure merge of role templates into a composed role's materialized `permissions` + `visible_tags` |
| `RBAC::RoleComposition` | `src/rbac/role_composition.cr` | Write-time normalization that keeps a composed role's rights derived from its templates (compose / detach) |
| `RBAC::RoleTemplateImpact` | `src/rbac/role_template_impact.cr` | Dry-run impact of a proposed template content on every composed role that references it |
| `RBAC::FieldVisibility` | `src/rbac/field_visibility.cr` | The one recursive schema walker: read masking, submitted-write violations, changed-path violations, field visibility |
| `RBAC::Validator` | `src/rbac/validator.cr` | Authoring-time validator for permission definitions, context sets, and named scopes |
| `Doctype::NamedScope` | `src/doctype/named_scope.cr` | A named, server-defined predicate over a doctype's own fields |

### Permission grammar

Each permission in a role follows this structure:

- **`action`**: the operation the permission grants. One of `read`, `create`, `update`, `delete`, `*` (wildcard — matches all), or a named action (e.g. `promote`, `archive`)
- **`on`**: a dot-separated path in `domain.DocType` format. Supports wildcards: `*.*` matches all doctypes in all domains (admin role only). The bare domain form (`"on": "hr"`) is the domain-wide scope: it covers every doctype in the domain, at every level of a composition path. A nested two-segment path (`hr.Employee.Comment`) names a sidecar host-scoped path and keeps prefix matching — a permission on the host covers the sidecar operation (see [sidecar.md](sidecar.md)). A document child (`member_of`) does not inherit its parent's line: the enforcer checks every level of the composition path against its own line on the bare doctype (`read on crm.Order` AND `read on crm.Line`), and a full composition-path line (`crm.Order.Line`) does not substitute for the per-level lines — see [Enforcement rules](#enforcement-rules). The definition-plane children of `core.DocType` (`CollectionView`, `DocumentView`) are the one document-shaped exception: the metadata gate governs them, so a single line covering the composition path — or naming the child doctype — is enough. A `domain.*` form is not valid grammar (the wildcard path is only valid as `*.*`) — write the bare domain for a domain-wide scope.
- **`scope`** *(optional)*: a single alias string or an array of alias strings naming named scopes declared on the leaf doctype. Roles cannot author custom query predicates — they reference reusable, server-defined predicates only. When multiple aliases are listed, they combine with OR semantics at enforcement time. A wildcard target `*.*` cannot carry a scope: a wildcard names no doctype to resolve the alias against. Absent `scope` or `$all` is unrestricted.
- **`except`** *(optional)*: an array of concrete `domain.Doctype` paths subtracted from the permission's `on` reach. A target matching any entry never matches the permission, even when it matches `on`; entries prefix-match exactly like `on` (an entry on `core.DocType` also excludes `core.DocType.Comment`). No wildcards — entries are validated at parse time (`Permission.from_json`, so authoring-time validation surfaces them as per-line errors and role loading fails loud on a malformed stored role). This is pure path arithmetic, not a deny system: it only shrinks what one line matches, so a scoped re-grant on the same paths becomes meaningful alongside a blanket line. Absent `except` parses as `[]` and `to_h` round-trips it. For the global audit and document-history queries, `AuthContext#wildcard_exclusions` exposes resolved wildcard carve-outs: carve-outs are unioned conservatively across wildcard lines, a carve-out on a wildcard line with its own `except` entries stays applied, and a plain unrestricted global `*.*` line (no `except`) supersedes every carve-out.

The `scope` field accepts:

- **`$<named_scope>`** — references a named scope declared on the leaf doctype (e.g. `"$mine"`, `"$active_only"`). The enforcer expands the alias against the target doctype definition at enforcement time.
- **an array of `$<named_scope>`** — grants read on rows matching **any** of the listed named scopes (OR semantics), e.g. `["$mine", "$global"]` grants access on rows owned by the actioner OR rows with no owner.
- **`$all`** — the explicit unrestricted sentinel. Equivalent to omitting `scope` entirely. When `$all` appears in an array, the whole permission collapses to unrestricted.
- **omitted** — the permission is unrestricted (matches every row).

```json
// Unrestricted — grants read across all rows of production.Project.
{"action": "read", "on": "production.Project"}

// Domain-wide — grants read on every doctype in the hr domain.
{"action": "read", "on": "hr"}

// Explicit unrestricted (same as above).
{"action": "read", "on": "production.Project", "scope": "$all"}

// Restricted via a named scope — grants read only on projects the
// actioner owns (where the `mine` named scope's `where` matches).
{"action": "read", "on": "production.Project", "scope": "$mine"}

// OR of named scopes — grants read on personal projects (owned by the
// actioner) OR on global projects (no owner). Each alias's `where`
// predicate is OR-ed against the others within this permission.
{"action": "read", "on": "production.Project", "scope": ["$mine", "$global"]}

// Blanket update with a carve-out: matches every doctype except the two
// definition surfaces, letting a scoped re-grant on those paths apply.
{"action": "update", "on": "*.*", "except": ["core.Domain", "core.DocType"]}
```

The parser normalizes the legacy single-string form (`"scope": "$mine"`)
to a one-element array and serialises back in the array form. This
tolerance exists only when the system reads stored role content —
enforcement loads, reads, and audit views. Every write path requires the
array form: the `iam.Roles` definition declares `scope` as `type: array`,
so a string scope in a write body fails schema validation with `must be
an array` before the RBAC permission validator runs. Editors must emit
the canonical array form.

### Named scopes

A named scope is a reusable, declarative predicate over a doctype's own fields, declared on the doctype definition itself. Permissions reference them by alias; the enforcer expands the alias to the underlying `where` map at enforcement time.

**Declaration** lives on `{domain}.{Doctype}.definition.content.scopes`:

```yaml
# production.Project/definition.yml
fields:
  owner_id: { type: reference, doctype: 'iam.Account' }
  status:   { type: enum, values: [planned, active, on_hold, completed, cancelled] }
scopes:
  mine:
    description: "Projects owned by the actioner"
    where: { owner_id: '$self' }
  active:
    description: "Projects in the active status"
    where: { status: 'active' }
```

The `where` value grammar (a `ScopeValue`):

- a **literal** (compared verbatim against the field's content value)
- **`$self`** — the actioner's account id, matched against **both** stored forms: the fully qualified reference value (`iam.Account.<id>`, what a `reference` field targeting `iam.Account` stores) and the bare id (what a plain `string` field holds — e.g. a create hook writing `ctx.root.owner_id = ctx.actor.id`, see [`lua-engine.md`](lua-engine.md#ctxactor)). Either storage form satisfies the predicate, so a `$mine` scope works unchanged whether the owner field is reference-typed or a plain string.
- **`$<context_set>`** — a domain-declared context set, resolved at request time by `ContextResolver` into an array of values (membership-tested against the field's content value). `$my_teams` is not a built-in token: `ScopeValue.parse` maps every value that starts with `$` and is not `$self` / `$null` / `$organizational_unit` to `ContextSet`, so the name after the `$` is a key in the domain's `context_sets` map. `$my_teams` resolves only because the domain declares a set with that name — the production fixture declares `my_teams: { from: TeamMember, where: { account: $self }, select: $parent_id }`. An undeclared name fails authoring-time validation and, at runtime, fails closed. On an **`array` container field**, a `$<context_set>` value may also carry `contains`/`overlaps` (`machines__overlaps: $my_machines`) — the set-membership generalization that scopes rows by a JSONB array of references (see the container bullet under operator semantics). `EnforcerSupport.load_scope_inputs` resolves the whole domain's set map once per enforced read/write/list, so a named scope that references no set does not add a per-scope query on top of that.
- **`$null`** — matches rows where the field is absent or its content value is JSON null. Lets a named scope express `IS NULL` predicates (e.g. `global: { where: { owner_id: $null } }` matches rows whose owner is unassigned — global resources not owned by any account). Combines with other aliases through the permission's OR semantics, so a single permission line `["$mine", "$global"]` cleanly expresses "rows I own OR rows nobody owns". Valid only with `eq`.
- **`$organizational_unit`** — the actioner's own `iam.Account.organizational_unit` value (a folder-like path such as `/`, `/engineering/`, `/engineering/backend/`). Resolved per request from the account projection (trusted bypass, see `RBAC::ScopeContext`) and compared against the field's content value — e.g. `where: { ou: '$organizational_unit' }`.

The `where` field names may carry an **operator suffix**, using the same `__op` grammar as `Document::List` filter keys: `ou__starts_with`, `title__match`, `priority__gte`, `price__gte`, and so on. A bare field name means `eq`. The valid operators for a field are exactly the ones `Util::PredicateCompiler.allowed_operators` serves — the derived set from the field's declared `filters` capabilities (plus the `in`/`ne` ride-alongs on `eq`) intersected with the field type's runtime ceiling — and a field with no declared `filters` accepts `eq` only (see the D4 caveat below). The reserved field tokens **`$parent_id`** (reads the system-managed parent linkage stored at `meta->>'parent_id'`) and **`$doc_id`** (reads the row's own `projections.id` — the identity of a `core.Domain` row lives in the row id, not in content) accept only `eq`/`ne`. Both tokens match the exact bound value and its prefix-stripped bare id: `$doc_id` strips the scoped doctype's `{domain}.{Doctype}.` prefix and `$parent_id` strips the child's parent doctype prefix. `eq` matches either form; `ne` excludes both (`NOT (lhs = ANY(…))`), so a qualified reference value matches a bare row id and a genuinely qualified row id (`core.DocType` rows, imported fixtures) still matches its exact form. Operator and value restrictions are enforced at authoring time by `RBAC::Validator`, which asks the shared compiler's `serves?` matrix for every value shape — authoring admits exactly what the runtime compiles. One engine serves every enforcement surface: the list path and the parent gate compile the tokens against the `projections` columns, and the single-row gate (`EnforcerSupport.row_authorized?`) compiles the same predicates against the target row — so a row a scoped list shows is also readable, updatable, and deletable one-row-at-a-time, and `$null` means `IS NULL` on both paths.

#### Operator semantics in SQL (the unified compiler)

`Util::PredicateCompiler` (`src/util/predicate_compiler.cr`) is the single owner of predicate → SQL compilation. `RBAC::ScopePredicateSql` resolves a scope's values (stored forms, `$self` principal forms, context-set rows) and hands the resolved predicates to the core; `Document::FilterCompiler` validates the user filter grammar loud and delegates to the same core. The named-scope list path (`ReadEnforcer`), context-set resolution (`ContextResolver`), and the user filter surface therefore agree by construction on operator behaviour:

- **`Eq` against `$<context_set>`** — chunked membership over the resolved values: `content->>'field' = ANY(ARRAY[$n, …])`, at most 1000 binds per group, longer sets split into OR-combined groups. An empty or unresolved set emits `FALSE` (no rows).
- **`Ne` against `$<context_set>`** — `NOT (... = ANY(...))` over the resolved values, keeping the membership form at any resolved count (a single-value `IS DISTINCT FROM` rewrite would match absent-field rows and widen access). Against an empty or unresolved set this emits `FALSE`, **fail closed**: "not in an empty set" is vacuously true for every row, and emitting that would widen access when a dependency fails to resolve.
- **`In` (an array of literal strings)** — one bind per entry through the same chunked membership emitter; admission follows the field's derived operator set, exactly like the user grammar (text scalars, enums, numerics, and single-value references admit it; the money, range, and container ceilings exclude it).
- **Numeric fields (`integer` / `duration`) with `Eq` / `Ne` / `In`** — the data binds go through `jsonb_as_numeric` with `::numeric` casts, the same shapes the user surface compiles (`route_typed_comparison`): a scope value of `100.0` matches the stored `100`, a single-value `ne` keeps the `IS DISTINCT FROM` form, and a set or `in` array compiles as chunked numeric membership. `Eq`/`Ne` ride the numeric route only when the field declares the `equality` / `comparison` capability that creates the `btree_numeric` index; `$self` / `$organizational_unit` and boolean fields keep the text extract (booleans have a plain text btree, matching the user grammar). A non-numeric literal or `in` entry on such a field is refused at authoring time, and a non-numeric runtime context-set value fails closed (`FALSE`) before it reaches the `::numeric` cast — a bad value is a no-match, never a database error.
- **`Gt`/`Gte`/`Lt`/`Lte`/`Contains`/`Overlaps`/`Within`/`Currency`** — dispatch is **field-driven**, in order: a range operator routes to `range_clauses`; a `money` field routes to `money_clauses` (which covers the `currency` operator and numeric comparisons — including plain `eq` — on the money value member); a typed field (integer/duration/boolean) routes to `typed_clauses`; a text field falls back to a text comparison for gt/gte/lt/lte and fails closed (`FALSE`) for every other operator. Field-driven routing (not operator-driven) is what keeps `price__gt` on a money field comparing the numeric `value` member instead of the raw JSONB text. `Between` is a user-grammar production only (it needs a two-bound array value the scope grammar cannot express) — scope authoring refuses it, and the trusted runtime keeps it a no-match.
- **Datetime and date bounds** — a scope literal on a `datetime` or `date` field normalizes like the user grammar: an offset-bearing value resolves to UTC, a relative value (`-7d`) resolves per request to the operator's calendar edge, and a relative value carrying a clock unit is refused on a `date` field at authoring (the stored date has no clock to keep).
- **JSONB container fields** — an `array` field, or a `reference` field with `collection: true`, gets a **field-driven pre-dispatch** before the per-operator emitters: `content->>'field'` on such a row serializes the whole array into one text blob, so scalar comparison is meaningless (and a scalar `Ne` would fail open). The container surface is: `Eq`/`Overlaps` → any-membership, one top-level string-element test (`content->'field' ? $n`) per stored form, OR-combined; `Contains` → all-of, `content->'field' @> $n::jsonb` (a value with several stored forms — `$self`, or any value on a reference collection — becomes one single-element `@>` per form, OR-combined, AND across values); `$null` with `Eq` → `content->>'field' IS NULL` (text extraction, so an absent field and an explicit JSON null both match); every other operator → `FALSE`. Values on a reference-collection field expand to their bare + qualified stored forms (`reference_binds` against the field's declared target), so a context set projecting bare `$doc_id`s and one projecting qualified reference values both match. An empty or unresolved `$<context_set>` fails closed (`FALSE`). On a **collection reference** the served surface is `eq` only — the validator refuses `contains`/`overlaps`/`ne`/`in` arrays there, because the container path binds exact ids. PostgreSQL provides no `&&` overlap operator for jsonb on the supported versions (14+), which is why any-membership compiles to per-element `?` tests rather than an array-overlap operator. One asymmetry against the user grammar is deliberate: a multi-value scope bound (`eq` against a two-value set) reads as **any-element** — the OR-combined element tests match every row holding at least one value — while the user surface's `tags__eq=[a, b]` is an alias of `contains` (all-of). The scope grammar binds one value per predicate, so there is no all-of form to alias.
- **Authoring parity (the D4 caveat)** — `RBAC::Validator` keeps admitting `eq` on a field with no declared `filters` capability, matching the observable `Document::List` surface. Aligning with the user-path capability rule would make re-publishing deployed domains fail authoring validation. The cost: a scope predicate may run on an unindexed field.

Named scopes are **stateless predicates** — they have no DB cost at request time beyond reading the doctype definition (which is cached, see `Doctype::DefinitionStore`). This differs from context sets, which run an actual query per request.

Named scopes are also **query-time filters**: the agent read tools (`list_documents`, `aggregate_documents`) and the HTTP document list/aggregate route (`?scope=<name>`) accept a `scope` parameter naming one declared scope, and `Document::List` AND-compiles it through `ScopePredicateParser` + `ScopePredicateSql` (`Document::List.build_named_scope_clause`) with the calling account's context — `$self` and context sets bind to the caller, exactly as at enforcement time. The RBAC scope clauses are untouched: a query-time scope only narrows what the caller can already see. The tool layer raises `InvalidParams` on an unknown name; the HTTP route answers the service's 422 `Unknown scope`.

### Context sets

Domain-owned, defined on `core.Domain` under `definition.content.context_sets`. Each context set describes a query:

- **`from`**: a DocType in the same domain
- **`where`**: field-value predicates (may reference `$self`, `$organizational_unit`, or other context sets via `$set_name`; field names may carry the same `__op` operator suffixes as named scopes, including `contains`/`overlaps` on `array` fields — the many-to-many hop: a set derived from the rows of a bridge doctype whose account field is a JSONB array of references)
- **`select`**: the field to project from matching rows

Both `where` field names and `select` accept the reserved tokens **`$parent_id`** and **`$doc_id`**. `$parent_id` reads the system-managed parent linkage stored at `meta->>'parent_id'` (set when a child document is created via its parent's nested route); `$doc_id` projects the row's own `projections.id` column. This lets a context set scope by ownership rather than by a content field — e.g. resolving the teams a caller belongs to from `TeamMember` child rows, or projecting the qualified ids of `core.DocType` rows (the row id is the `{domain}.{Doctype}` form `core.DocumentView.parent_doctype` stores) for the domain-editor scopes on the `core` domain document (see [`domain-editors.md`](domain-editors.md)). In both `where` and named scopes, `$doc_id` and `$parent_id` match both bare and qualified forms: a context set that `select`s a reference field yields the qualified `{domain}.{Doctype}.{id}` form while `projections.id` is usually a bare ULID, so the compiled predicate binds the exact value and the prefix-stripped bare id (`$doc_id` strips the set's `from` doctype prefix, `$parent_id` the parent doctype prefix).

Context sets are resolved at request time by `ContextResolver`, which walks the dependency DAG in topological order and memoizes results per domain. The set's `where` predicates are compiled by the same `RBAC::ScopePredicateSql` → `Util::PredicateCompiler` path the named-scope list path uses — a context set whose dependency resolves to an empty set fails closed (no rows), for both `Eq` and `Ne`. Without a preload, the `from` doctype definition is fetched (cached) whenever a predicate needs a type-aware builder: comparison / range / currency operators, `Eq`/`Ne` on `array` or collection-reference fields (the JSONB container shape detection), and `in` (the stored-form expansion of its entries). This is a trusted-bypass component — it reads raw projections directly.

`ContextResolver` also accepts an optional `RBAC::MetadataPreload`. With a preload, it reads the scope context, domain context sets, and required definitions from that object. It still runs context-set source queries on the supplied data connection. The preload itself holds no connection and performs no reads. Without a preload, the resolver loads the metadata through the supplied connection. The read-list path passes the optional preload through scope and parent-chain evaluation.

### Named scopes vs. context sets

| Concept | Where declared | What it means | Server-side resolution | Examples |
|---|---|---|---|---|
| **Context set** | `core.Domain.content.context_sets` | Cross-doctype query that returns a *dynamic value set* per request | `ContextResolver` runs the query, memoizes per request | `$my_teams` (a set the domain declares — e.g. the teams the actioner belongs to) |
| **Named scope** | `{domain}.{Doctype}.definition.content.scopes` | A predefined predicate over *this doctype's own fields*, static | `ScopeExpander` expands `$<name>` → `Hash(field, ScopeValue)` once. No DB query. | `$active_only` → `{active: true}` |

Both coexist. A named scope's `where` may itself reference `$<context_set>` to encode "rows whose `team` field matches any of the teams the actioner belongs to" — the named scope acts as a reusable wrapper around the dynamic context set value.

## AuthContext

The `AuthContext` struct is the identity token passed through every document service call. It bundles a `Principal` that is either:

- **`Principal::System`** — full bypass, used for internal operations (migrations, projection triggers, replication) and specs.
- **`Principal::Real`** — an authenticated caller with a loaded `ActiveRole`. Two built shapes share the reserved identities: `AuthContext.authenticated` (a real account id) and `AuthContext.anonymous` (the reserved `"anonymous"` id, carrying the seeded `iam.Roles.anonymous` role — see [HTTP integration](#http-integration)). `AuthContext.denied` also builds a `Real` principal with the `"anonymous"` id and an empty role — the fail-closed fallback for a nil fiber-local context.
- **`Principal::Preview`** — a capability principal scoped to one draft domain. Built from a `typ: "preview"` JWT after the caller's real identity proved `create core.DocType` against the draft; the principal bypasses the role/permission system entirely and gates purely on domain identity. See [`draft-domains.md`](draft-domains.md#preview-mode).

```crystal
# System bypass (used internally)
ctx = AuthContext.system
ctx.system?  # => true
ctx.account_id  # => "system"

# Real authenticated principal (used for HTTP requests)
role = ActiveRole.from_projection_content(projection_content)
ctx = AuthContext.authenticated("account_abc123", role)
ctx.system?  # => false
ctx.account_id  # => "account_abc123"
ctx.principal.active_role.role_id  # => "crm_editor"

# Anonymous principal (credential-less request, seeded iam.Roles.anonymous role)
ctx = AuthContext.anonymous(role)
ctx.account_id  # => "anonymous" — reserved identity, audit-log exclusive with "system"
ctx.can?("read", "core", ["Currency"])  # => follows the anonymous role's permissions

# Preview principal (capability token issued by /preview-session)
ctx = AuthContext.preview("account_abc123", "_draft_domain")
ctx.preview?  # => true
ctx.preview_domain  # => "_draft_domain"
ctx.account_id  # => "account_abc123" — attributed in mutation audit log
```

The `AuthContext` carries both the identity string (used as `actioner_id` in mutation logging) and the role's permission map (used by the enforcers). It has no I/O — the `can?` method is a pure lookup against the role's permissions. `can?` does not apply the app-grant ceiling; the enforcers apply it separately. `AuthContext#operator_authorized?(action)` is the shared gate for transversal operator surfaces: it is true only for an unrestricted wildcard `*.*` (`CanResult::All`) with no app-grant ceiling (`app_grant.nil?`) and never for a preview principal. `AuthContext#wildcard_exclusions(action)` returns the resolved `except` carve-outs for a wildcard line, or `nil` when the caller holds no unrestricted global wildcard for that action.

Scope semantics of the reserved `"anonymous"` identity: `$self` resolves to the literal `"anonymous"` (no account row carries that id, so `$self`-scoped grants are inert), and `$organizational_unit` resolves to `"/"` (the root-safe fallback `AccountLoader.organizational_unit` applies to a missing account).

## Enforcement

### How AuthContext flows through the system

Every document service accepts an `AuthContext` as its last parameter:

| Service | Signature |
|---|---|
| `Document::Create.call(…, auth_context, meta_overrides:)` | positional, defaults to `AuthContext.system` |
| `Document::Read.call(…, auth_context)` | positional, **required** (no default) |
| `Document::Update.call(…, auth_context)` | positional, defaults to `AuthContext.system` |
| `Document::Delete.call(…, auth_context)` | positional, defaults to `AuthContext.system` |
| `Document::List.call(…, auth_context:)` | keyword arg, defaults to `AuthContext.system` |
| `Document::Action.call(…, auth_context)` | positional, defaults to `AuthContext.system` |
| `Doctype::Create.call(…, auth_context)` | positional, defaults to `AuthContext.system` |
| `Doctype::Update.call(…, auth_context)` | positional, defaults to `AuthContext.system` |
| `Audit::List.call(…, auth_context:)` | keyword arg, defaults to `AuthContext.system` |
| `Audit::Rollback.call(…, auth_context)` | positional, defaults to `AuthContext.system` |

> `Read.call` has a required parameter because returning bypass-vs-restricted data has the most impact — every caller must consciously decide which principal they represent.

The `actioner_id` used for mutation logging is **derived from `auth_context.account_id`** inside each service. You never pass both — the identity and the authorization are unified.

### Where the enforcer is called

The enforcer is invoked **inside** each document service's `.call` method, at the top (after input parsing but before any DB mutation). This protects every caller equally — whether the call comes from an HTTP route, a migration script, a background job, or a spec.

- `Document::Create.call` → `WriteEnforcer.authorize_create(db, domain, doc_type, auth_context)`. For a child create, `Document::RelationResolver.resolve_create` first proves and locks the live parent chain. `Document::Create` then checks ancestor read access and the create grant. The resolver does not own permission policy.
- `Document::Read.call` → the class-level read gate (`ReadEnforcer.read_denied?` — a denial answers 403) + `ReadEnforcer.authorized?` + `ReadEnforcer.mask_content(...)`. The row check uses the fetched target state: a live target requires live ancestors, and only a deleted target sets `include_deleted: true` to select `410` for a visible tombstone. An invisible tombstone or a live target under a deleted ancestor keeps `404`. The same state rule applies after the lazy-migration lock. A tombstone `display_name` is omitted when its template uses an unreadable field. The trash list (`Document::List` with `include_deleted: true`) applies the same tombstone-label check to each row.
- `Document::Update.call` → `Document::Access.update`: class gate (`403`), chain lock and URL parent check (`404`), then `WriteEnforcer.authorize_update` with `include_deleted` set from the locked target state (`404` on a failed row check, `410` for a visible tombstone)
- `Document::Delete.call` → `Document::Access.delete` with the same order and target-state rule. Every owned child in the delete cascade passes the same access check before any write. One denial aborts the whole delete.
- `Document::List.call` → the class-level read gate (`ReadEnforcer.list_denied?` — a denial answers 403, see [Class-level vs row-level denial](#class-level-vs-row-level-denial)) + `ReadEnforcer.list_where_clauses(...)` merged into SQL + `ReadEnforcer.mask_content(...)` on items. A tombstone row in the trash list also passes `Document::TombstoneLabel` before its stored label is returned.
  - `list_where_clauses(db, domain, doc_type, auth_context, start_idx : Int32 = 1)` returns the OR-joined scope fragments **and their bound parameters** as a tuple. `start_idx` is the placeholder index for the **first** bound parameter the scope clauses emit, so callers can compose them after WHERE fragments that already occupy earlier placeholders. `Document::List.build_where_clause` reserves `$1` (`domain`) and `$2` (`doc_type`) for its base filters, then passes `start_idx: all_params.size + 1` so the scope clauses get `$3`, `$4`, … — their params are concatenated to the same `all_params` array in the same order. `parent_authorized?` likewise reserves `$1..$3` for `domain`/`doc_type`/`doc_id` and threads `start_idx: 4`. The default `start_idx: 1` preserves the standalone unit-test contract (scope clauses emit `$1`, `$2`, … when invoked directly).
- Nested child routes (`GET /Api/:domain/:doctype/:id/:rest`) → `ReadEnforcer.parent_authorized?` on the immediate parent before delegating to `Document::List` or `Document::Read` (see [HTTP Layer → Nested child routes](http-layer.md#nested-child-routes)). On these routes, the role permission for create, read, update, and delete checks **every level** of the composition path from the aggregate root (`domain.Parent.Child...`). **Each level must carry its own line**: `read on domain.Parent` AND `read on domain.Child` — a parent line does not cover the child doctype, and a full-path line does not substitute for the per-level lines. Row-level scope expansion evaluates each level's scope against that level's row (see `EnforcerSupport.chain_gate` and `parent_chain_scope_clauses`). `Document::RelationResolver` proves the actual `meta->>'parent_id'` links and locks the live parent chain root-first. `Document::Create` checks ancestor read access and the create grant. Cascade delete uses `Document::Access.delete`. For every action, `EnforcerSupport.dispatch_action` applies the app-grant ceiling **at every level**: each level needs grant coverage for the action (or a domain-wide grant), not only a parent or full-path prefix. A missing, wrongly linked, tombstoned, or out-of-scope parent answers the non-disclosing `404`; a class-level denial answers `403`. The flat child route (`GET /Api/domain.Child`) is a convenience, not a bypass: it needs a `read` line on the child and narrows the rows by the parent chain (`meta->>'parent_id' IN (parents satisfying their scope)`). Sidecars are the exception: the host line covers the nested sidecar grant by prefix (`read hr.Employee` ⇒ `read hr.Employee.Comment`), with no nested config line.
- `Document::Action.call` → `Document::Access.action`: class gate (`403`), chain lock and URL parent check (`404`), then `WriteEnforcer.authorize_action` with `include_deleted` set from the locked target state. A visible tombstone answers `410` before the script; a missing or invisible target answers `404`
- `Doctype::Create.call` → `WriteEnforcer.authorize_create(db, "core", "DocType", auth_context)`
- `Doctype::Update.call` → class gate (`403`), then `RowAccess.lock_chain` on `core.DocType`, then `WriteEnforcer.authorize_update`. The chain lock takes the owning `core.Domain` first and `core.DocType` second; the service holds both from the first read through the write, in the same order as document PATCH and teardown. App-scoped class and row denials register their audit event on the transaction end; the event is written on the released connection after COMMIT or ROLLBACK.
- `Document::ReferenceCheck.check(db, definition, document, auth_context)` → runs inside `Document::Create` and `Document::Update` for every `reference` field with `dangling: false`. The existence and `filter` lookup delegates to `Document::List.call(auth_context:)`, so the target doctype's read grant and read scope apply. A target the caller cannot read is refused with the same `reference_filter_mismatch` code as a missing one — the reference check never answers 403 and never reveals which ids exist. A `dangling: true` field skips the lookup entirely. See [`doctype-system.md`](doctype-system.md) → Reference existence check.
- `Audit::List.call` — document-history scope → the class gate (`ReadEnforcer.read_denied?`, 403) then `ReadEnforcer.authorized?` (404); global scope → unrestricted (`All`) wildcard `read` permission (a `Scoped` result answers 403). Wildcard `except` carve-outs apply to plain and aggregate history queries.
- `Audit::Rollback.call` → `WriteEnforcer.authorize_update(db, domain, doc_type, doc_id, auth_context)` for a plain rollback, or `WriteEnforcer.authorize_restore(...)` for a restore (the target is a delete, or the document's latest mutation is a delete). `authorize_restore` is the tombstone-tolerant variant: same class-level `update` check, but the row and its ancestor chain are evaluated as they were pre-delete (`deleted_at` ignored), because the rows a restore authorizes are exactly the tombstones it brings back. The cascade-child preflight uses it too. Cluster rollback preflights every affected document: restore branches use `authorize_restore`, re-tombstone branches use `WriteEnforcer.authorize_delete_tombstone`. One denial aborts the whole operation. See [`audit.md`](audit.md) → Cascade restore.
- **Artifact upload** → `auth_context.account_id` is used as `created_by` (no separate enforcer; artifact storage is a simple INSERT). The route rejects the system bypass (403) and the anonymous principal (401) — the anonymous fallback would otherwise open a write channel no role permission governs.

### HTTP integration

Every HTTP route extracts the `AuthContext` via `Helpers.auth_context(env)` and passes it to the underlying service call. The `AuthHandler` middleware (registered before routes) decodes the JWT, loads the active role, and sets `Fiber.current.auth_context`. When auth is disabled (test mode), `Helpers.auth_context` returns `AuthContext.system`.

**The anonymous fallback.** A protected route that receives **no credential at all** does not answer 401. The handler loads the seeded `iam.Roles.anonymous` role (one indexed read on `projections`) and pins `AuthContext.anonymous(role)` on the fiber; the request then runs through the standard enforcers, so the anonymous role's read grants are the public API surface. The role document is the feature's only switch:

- Grants on `iam.Roles.anonymous` are editable in the role editor only by a caller at level 100 (admin by default); a lower caller gets `403` on update, delete, action, and rollback. The seed ships read on `core.Currency` (the money registry public clients resolve).
- Deleting the role (or its absence on a fresh install without seeding) re-disables the fallback: the handler answers 401 — fail closed.
- A **presented but invalid** credential (bad signature, unknown role, inactive app, failed DPoP check) always answers 401 — a broken token never downgrades to the anonymous principal. Only the complete absence of a credential engages the fallback.
- The fallback lives in the HTTP middleware only. The WebSocket route (own auth, `4401` close), the MCP surface (own bearer verification), and the identity routes (`require_account` reads the JWT `sub` → 401) never run under the anonymous principal.
- Existing `account_id == "anonymous"` guards keep the rest of the system closed: assistant access is refused, no usage-ledger rows are written, and account-management routes answer 401.

**Role content cache.** Every role lookup — authenticated JWT, anonymous fallback, static API key, login, refresh, MCP dispatch, OAuth consent, assistant gate — reads `iam.Roles` content through `IAM::Helpers.find_role_content`, which serves from the process-local `IAM::RoleStore` cache. The contract mirrors the doctype definition cache: `Event::Subscriber::RoleCache` evicts the mutated role's entry on every `fanout:iam.Roles:*` message (create, update, delete), and entries reload past `cache.staleness_ttl_s` when a fanout is lost (`0` disables the bound). The process cache is installed by `main.cr` for the server command only — CLI commands and the spec suite read through uncached (`PassThrough`), so a truncated projections table never serves stale roles mid-suite. Cached content is shared read-only across fibers; a mutation's visibility to concurrent readers is bounded by the Pub/Sub round trip, exactly like the doctype definition cache.

The critical safety invariant:

- **`AuthHandler.enabled? == true` and fiber-local is nil** → `Helpers.auth_context` returns `AuthContext.denied` (fail-closed). Every enforcer check on a denied context returns denial.
- **`AuthHandler.enabled? == false`** (test mode) → `Helpers.auth_context` returns `AuthContext.system` so tests run unrestricted.

The `AuthContext.system` values used as defaults in service signatures ensure that internal callers (migrations, background jobs, specs) continue to work without passing an explicit context — but when called from the HTTP layer, the extracted context is never the bypass variant unless auth is deliberately disabled.

### Enforcement rules

- **Layer-1 app-grant pre-check** (Phase 3). `EnforcerSupport.dispatch_action` owns the app and role path rules. For a document-child path, the app needs the action grant at every bare level, or a domain-wide grant. A parent-only grant does not cover a child. This rule applies to read, list, create, update, delete, and named actions. Sidecars keep the host-prefix rule. `DocType` views and structural metadata keep their exceptions. A present-but-empty `EffectiveScope` denies. When `app_grant` is `nil`, no app ceiling applies. Resource scope is not intersected with the grant; the role's scope predicates still apply. See [`app-system.md`](app-system.md#layer-1-enforcement-phase-3). The audit global list denies app-scoped callers because one concrete grant cannot cover a cross-domain view.

- **`ReadEnforcer`** — enforces reads (single document and list):
  - System actions (`Principal::System`) bypass.
  - **Class-level denial first** (`read_denied?` / `list_denied?`): a caller that holds no read permission on the doctype at all — role denial, or the layer-1 app-grant ceiling — answers 403 on the primary read surfaces. See [Class-level vs row-level denial](#class-level-vs-row-level-denial).
  - Loads the active role; a grant holder that cannot see a specific document answers the non-disclosing 404 — an inaccessible document is indistinguishable from a missing one.
  - Expands the permission's `scope` alias against the target doctype definition (fetched via `Doctype::DefinitionStore`; cached per request). Resolves any `$<context_set>` references inside the named scope's `where` via `ContextResolver`. Evaluates the row through the shared single-row gate (`EnforcerSupport.row_authorized?`): the row must exist and satisfy the scope predicates compiled to SQL by the same `RBAC::ScopePredicateSql` the list path uses. Ordinary reads require a live row and live ancestors. Only a deleted target uses the any-state check, which relaxes `deleted_at` so a visible tombstone can answer `410`; relation and scope still apply, and an invisible tombstone answers `404`. Once `Cron::TombstoneContentPrune` clears a tombstone payload, a content-based scope fails closed for that row and for its ancestors, so an absent field cannot widen access. The delete trigger records `meta.payload_pruned: false`, so a deleted document with original content `{}` still matches its scope before the prune; legacy empty tombstones without that marker stay fail-closed.
  - For list queries, injects the expanded `where` as SQL WHERE fragments (one OR-clause per matching permission). A scoped list stays scope-narrowed, possibly empty — row-level scoping never turns into a 403.
  - **`parent_authorized?`** gates nested child routes: before listing or reading a child, the immediate parent document is checked for read access (named scope on the parent doctype resolved, existence + not-deleted verified in one SQL statement). A class-level read denial on the parent doctype answers 403; a grant holder that cannot see the parent gets the non-disclosing 404.
  - **Document children are reached through the parent — every level needs its own line.** A document child (`member_of`) is always accessed through its parent: there is no unnested access. The nested route checks the parent first, then the child, and **both levels must carry a `read` line**: `read on domain.Parent` AND `read on domain.Child`. A line on the parent does NOT cover the child doctype, and a full composition-path line (`read on domain.Parent.Child`) does not substitute for the per-level lines. A missing line at any level is a class-level denial (403); a row outside that level's scope is a non-disclosing 404. With deeper nesting the rule repeats: N levels need N lines and N scopes, each evaluated against its own row. A domain-wide line (`on: domain`) or a wildcard line (`*.*`) covers every level. On child create, `Document::RelationResolver` follows the full `member_of` chain, verifies every actual `meta->>'parent_id'` link, and locks the live parent chain. `Document::Create` checks per-level ancestor read access, row scope, and the create grant through the enforcers. Cascade delete applies the same row gate through `Document::Access.delete`. A missing, unlinked, tombstoned, or out-of-scope parent answers the non-disclosing 404; a class-level denial answers 403.
  - **The flat child route is a convenience, not a bypass.** `GET /Api/:domain/:Child` (and the single-child read) applies the same rule: the caller needs a `read` line on the child doctype, and the child rows are narrowed by the parent chain — a child row is visible only when its ancestors satisfy their own scope lines. The narrowing is a chain of `EXISTS` subqueries over `meta->>'parent_id'` (`EnforcerSupport.parent_chain_scope_clauses`), so a child with a missing or tombstoned ancestor is unreachable. The same chain applies on the nested route's child list and on writes (`update` / `delete` / named action on a child require the parent chain to be readable).
  - **Sidecars are a different rule.** A sidecar (`core.Comment` attached to a host) follows the `Host.Sidecar` path: the host line covers the nested grant by prefix (`read hr.Employee` ⇒ `read hr.Employee.Comment`). The host read check covers the full ancestor chain. A named scope on the nested sidecar target is rejected and refused at runtime. A caller with `read core.Comment` lists comments through the flat endpoint; a comment attached to a host is reached through the host, which must be readable. See [`sidecars`](sidecar.md).
  - **Definition-plane and structural exceptions.** The children of `core.DocType` (`CollectionView`, `DocumentView`) and the structural metadata doctypes (`core.DocType`, `core.Domain`) are governed by the metadata gate, not by document composition: they need no ancestor line and no parent-chain scope.
  - Applies a field-level read mask based on `visible_tags` on serialization.

- **`WriteEnforcer`** — enforces writes (create, update, delete, named action):
  - System actions bypass.
  - Create: the row does not exist yet, so `scope` is **not consulted** at create time. A matching `create` permission alone authorises the action; row-content rules belong to Lua `create(ctx)` lifecycle hooks (the `core.DocumentView` domain-editor gate) or — when the persist path bypasses hooks — a Crystal gate in the service (`Domain::Editors.authorize_doctype_create?` in `Doctype::Create`, `Domain::Editors.authorize_draft_from?` in `Domain::Draft.create_from` — the draft-from-live route — see [`domain-editors.md`](domain-editors.md)). The hook receives `ctx.actor` (identity, role, the create permission's scope alias, and the caller's resolved context sets) so it can force field values the role author intended (e.g. `$mine` → `author_id = ctx.actor.id`) and call `ctx.error(...)` to reject rows that don't meet constraints RBAC cannot express. See [Lua Engine → ctx.actor](lua-engine.md#ctxactor).
  - Update/Delete/Action: the target document must satisfy the permission's expanded named scope. **Each action is checked against its own permission `action` value** — `update`, `delete`, or the named action. Delete does NOT reuse the `update` permission; a role that may update but not delete must declare a separate `delete` permission. The matching hooks likewise receive `ctx.actor` with the scope alias of their own action's permission.
  - A class-level denial answers `403` before a target row read. A missing row or row-level denial answers `404`. A visible tombstone answers `410`.

> **`app.App` (Phase 1):** app registration uses the standard model with no special-case action. The seeded `admin` and `editor` roles (`create`/`update`/`delete` on `*.*`) can manage apps; `viewer` (`read` on `*.*`) can read but not write. A `manage_apps` gate is deliberately absent in this phase — see [`doc/backend/app-system.md`](app-system.md#rbac).

> **`core.SystemSettings` (runtime settings):** the editor and viewer seeds carve the doctype out of their wildcard grants — `except: [core.SystemSettings]` on the editor's `create`/`update`/`delete`/`read` lines and the viewer's `read` line — so the default posture is admin-only (settings expose infrastructure details app-facing roles do not need; see [`system-settings.md`](system-settings.md)). A bespoke operator role can still be granted `read`/`update core.SystemSettings` explicitly. The Lua lifecycle script refuses every create except the seed principal and every delete, for everyone.

### Class-level vs row-level denial

Every denial belongs to one of two classes, and the answer follows the class.

A **class-level denial** means the caller holds no permission for the operation on the doctype at all — the role's permission map has no matching line, or the layer-1 app-grant ceiling refuses. Knowing that a doctype exists is acceptable; document existence is not. The primary document surfaces answer a class-level denial with 403, the same answer the write gates already gave:

| Surface | Gate consulted | Answer |
|---|---|---|
| Flat list, count and field aggregates | `ReadEnforcer.list_denied?` | 403 |
| Single-document read | `ReadEnforcer.read_denied?` | 403 |
| Nested child route parent gate | `ReadEnforcer.read_denied?`, then `parent_authorized?` | 403 / 404 |
| Nested child route child gate | `EnforcerSupport.dispatch_action` on the composition path (every level needs a line) | 403 / 404 |
| Flat child route (no child line) | `ReadEnforcer.list_denied?` / `read_denied?` | 403 |
| Sidecar host gate and sidecar read grant | `ReadEnforcer.read_denied?` / `sidecar_authorized?` | 403 |
| Audit document history | `ReadEnforcer.read_denied?` | 403 |
| Export | `ReadEnforcer.list_denied?` | 403 |
| Update / delete / named action | `WriteEnforcer.action_denied?` | 403 |

Three enforcer methods report the gate state as pure permission arithmetic — no database access, no row scope:

- `ReadEnforcer.list_denied?(domain, doc_type, auth_context, authorize_path = nil)` — true iff the read gate is `Denied` on a flat, non-metadata doctype. System and preview principals answer `false`.
- `ReadEnforcer.read_denied?(domain, doc_type, auth_context, authorize_path = nil)` — true iff the read gate is `Denied`; keeps the B-86 structural-metadata carve-out, so a caller whose grants reach structural rows reads them through the metadata gate. It drives the single-read 403, the nested parent gate 403, the sidecar host gate, the audit document-history 403, and the aggregate no-field answer.
- `WriteEnforcer.action_denied?(action, domain, doc_type, auth_context, authorize_path = nil)` — true iff the action gate is `Denied`. It drives the update / delete / named-action split: no permission for the action on the doctype at all → 403; a scoped caller whose row check fails (or the row is missing) → 404.

A **row-level denial** means the caller holds a grant (allowed or scoped) but cannot see the specific document — the row misses the permission's scope. A missing row uses the same `404` after the class gate passes. When the class gate denies, existing and missing rows both answer `403`. On a child doctype, an unreadable parent chain denies the row the same way: the single read answers the non-disclosing `404` and the flat list comes back empty, never a `403`. Row-level denials answer the non-disclosing 404: an inaccessible document is indistinguishable from a missing one. This is the contract that protects documents with manually assigned (enumerable) ids.

`ReadEnforcer.list_where_clauses` still emits `1=0` on a denial, but it serves only the composed fan-out surfaces (`Document::Backrefs`, `Document::Resolve`, `Artifact::Refs`, the audit child feed): there, one unreadable doctype must narrow to nothing instead of failing the whole response. The structural metadata doctypes (`core.DocType`, `core.Domain`) keep the B-86 metadata-gate contract: their lists never answer 403 (see Definition and domain visibility below).

### Field-level visibility

Fields carry free-form sensitivity `tags` (defined on `FieldDefinition`). The active role declares `visible_tags` — a **map keyed by doctype path** (`*.*`, `domain.*`, `domain.Doctype`, `domain.Doctype.Child`). The effective tag set for a doctype is the union of every entry whose key matches it (prefix-match, like a permission `on`); entries only add **within the map**. A field is visible when all of its tags sit in that doctype's effective set. Untagged fields carry the implicit `default` tag (`field_def.tags || ["default"]`), so they need `default` in the effective set like any other tag.

**The map replaces the default; it never merges with it.** A role with no `visible_tags` (absent, empty, or malformed) reads as `default: {"*.*": ["default"]}` — but a role that declares a map uses it verbatim. A natural-looking partial grant such as `{"hr.Employee": ["pay"]}` therefore hides every untagged field on **every other doctype**: their effective set is empty, `default` is not in it, and reads answer `200` with empty content (`data:{}` — no error, no hint; the fail-closed direction hides, it never leaks). Keep the wildcard entry alongside specific ones:

```yaml
visible_tags:
  "*.*":          [default]          # keeps untagged fields visible everywhere
  "hr.Employee":  [salary, personal] # adds the tagged fields on top
  "crm.*":        [finance]
```

Dropping the `"*.*": [default]` entry (or writing the map without it) reverts to the bare-map behaviour above; re-adding it restores visibility. The admin wildcard is `{"*.*": ["*"]}`.

The legacy array form (`[default]`) is still accepted on read and normalises to `{"*.*": [default]}` — the migration rewrites stored roles to the map form, and the tolerant reader keeps a rollback replay of a pre-migration mutation from failing. `RBAC::VisibleTags` owns the parse and the per-doctype union; `RBAC::FieldVisibility.field_visible?` takes the target doctype and resolves the effective set.

A field aggregate runs the tag check only for a caller that holds a read grant on the doctype. On a non-metadata doctype, a caller with no read grant at all answers 403 before any field check runs (`ReadEnforcer.list_denied?` — see Class-level vs row-level denial above). The structural metadata doctypes keep the empty-set aggregate for every field name — their lists never answer 403 (B-86), and `ReadEnforcer.read_denied?` reports the gate state (pure permission arithmetic, no database access); `Document::List` serves `Aggregate.empty_field_result` for it.

**Filters and sorting follow the same rule (S4).** A filter or a sort on a field the active role cannot see answers `403` (reason `invisible_filter_field` for a filter, the visibility message for a sort) — the same answer as the aggregate gate, before any type validation. `Document::List` and `Document::Export` apply the gate; internal integrity filters and sorts (`skip_authorization` / `skip_capability_check` / `skip_visibility_check`) stay exempt. The visibility rule thus covers reads, writes, transitions, aggregates, masks, CSV export, filters, and sorting. See [`document.md`](document.md) → `Document::List` → Filter syntax / Sort fields.

**Tagged fields cannot enter shared templates.** The projection's `display_name` label and `search` corpus are role-independent columns, so `RBAC::FieldVisibility` cannot scope them per caller. `Doctype::Validation` therefore rejects a `search` or `display_name` template that references a field carrying `tags` (directly, through a nested or ancestor path, or through the reserved `content` variable), and `Doctype::Check` reports `:error` for a stored definition that predates the gate.

### Definition and domain visibility (metadata gate)

`core.DocType` definitions and `core.Domain` rows are render-time metadata: the application builds the sidebar nav, every form, and every route load from them. A role that holds grants on a doctype's documents but no `read` line on `core.DocType` used to resolve an empty definition registry — every granted surface answered a misleading 404 (B-86).

When the generic read gate on `core.DocType` or `core.Domain` is **Denied** — the role holds no `read` line on the metadata doctype at all — `ReadEnforcer` consults `RBAC::MetadataGate` (`src/rbac/metadata_gate.cr`), pure permission arithmetic on the row id, no database access. A row is served when the caller holds any of the four reserved actions on what the row describes:

| Row | Served when the role holds any of `read`/`create`/`update`/`delete` on |
|---|---|
| `core.Domain` row `{domain}` | any doctype inside `{domain}` — the line's domain segment matches, or the line is wildcard-domain |
| `core.DocType` row `{domain}.{Doctype}` | that doctype — a line on `{domain}.{Doctype}`, a domain-wide line on `{domain}`, or a wildcard-domain line, minus `except` carve-outs |

Rules and edges:

- **Reading a doctype implies reading its configuration.** A nested route under `core.DocType` whose composition path is `["DocType", "CollectionView"]` or `["DocType", "DocumentView"]` passes the child gate when the caller holds a reserved action on the doctype the path descends from (the root `core.DocType` row id) — the same arithmetic as the definition row itself. Lists, single reads, and the row scope all follow: the configuration belongs to the doctype, so a reader of the doctype reads all of it. The rule is restricted to those two children by an explicit allow-list (`MetadataGate::DEFINITION_CHILDREN`); a doctype's other composition children and its sidecars are document-plane and keep their own grants. Writes are unaffected — creating or editing a view still needs its own `create` / `update` / `delete` grant on the child doctype or covering the composition path.
- A line targeted at the structural doctypes themselves (`core.Domain`, `core.DocType`, or a nested path under them) is definition-plane, not document-plane: it implies no document surfaces to render and never unlocks structural visibility. A caller holding only such lines keeps the fail-closed empty answer (a write-only structure role sees no domains and no definitions, exactly as before).
- A line on a nested path (`hr.Employee.Comment`) exposes no definition — `Permission#matches_path?` prefix semantics reject it for the parent definition, so lists and single reads agree.
- `except` carve-outs subtract with their normal prefix semantics: a two-segment entry (`iam.Roles`) removes that definition; deeper entries subtract child rows of a doctype, never the definition.
- **The metadata gate is a union with the generic gate, so it is monotonic — more permissions never remove visibility (B-123).** A row is readable when the generic gate allows it OR the metadata gate reaches it. On a **`Denied`** gate the metadata gate alone decides (the total-absence case). On an **`Allowed`** gate the generic path already serves every row. On a **`Scoped`** gate the scope clause and the metadata clause are OR-ed, so a scoped `read core.DocType` line (e.g. `$domain_editor`) can no longer hide a definition the caller's document grants reach — the definition list keeps the granted doctype and its pages resolve.
- Single reads (`authorized?`, `parent_authorized?`) and lists (`list_where_clauses`) share the rule, so counts and rows stay consistent; `read_denied?` mirrors it, so field aggregates over the structural doctypes answer the same gate state their lists do.
- The definition-child rule reaches lists and single reads through the same three entry points: `list_denied?`, `read_denied?`, and `authorized?` each take an optional `authorize_root_id` — the `core.DocType` row id the nested route descends from. `RestRoutes` passes the aggregate root on every nested GET, so `GET /Api/core/DocType/:id/collection_view` and `.../document_view` answer `200` for a role holding only `read {domain}.{Doctype}`.
- Preview principals never reach the gate (the `PreviewEnforcer` owns draft domains). The same holds for `ReadEnforcer.each_readable_doctype` — it branches on `preview?` before the permission walk (`can?` raises on a preview principal) and returns only the bound draft's doctypes (B-99). For non-metadata doctypes, the callback applies the full gate — the app-grant ceiling included — so the cross-doctype read surfaces (`Document::Backrefs`, the MCP `search_documents` tool) skip a ceiling-denied doctype instead of failing on it.
- **Doctype enumeration is batched.** `ReadEnforcer.each_doctype_batch` reads live `core.DocType` rows in deterministic `id` keyset batches. The default batch size is 100 and the maximum accepted size is 1000. Domain and live-domain predicates run in SQL. `each_readable_doctype` applies the same system, preview, role, and app-grant gates to each batch. Preview domain binding is also pushed into SQL. The iterator continues through the final short batch, so no doctype is silently dropped. The array-returning `readable_doctypes` adapter remains for the existing `AgentTools::Read.readable_doctypes` compatibility wrapper. New fan-out code uses the callback form.
- **An app-scoped caller (app token, app-owned API key) answers from its effective scope alone.** Each `EffectiveScope::Entry` becomes a role-shaped line — one per reserved action, the matching role lines' `except` lists folded to their intersection per action (the same fold `IAM::Helpers.build_effective_manifest` and `App::Discovery` apply) — and the user's role lines are not consulted on the metadata plane. The Layer-1 `read core.DocType` ceiling does not apply to app callers: the synthetic lines already fail closed when the scope resolves to nothing. So a grant on a doctype implies read on the definition it describes (B-86 applied to grants), a wildcard grant entry behaves as a domain-wide line with its carve-outs, a grant on the structural doctypes themselves unlocks nothing (definition-plane), and no `read core.DocType` grant entry is ever needed.
- The non-disclosing posture is unchanged: a caller with no grant on a doctype gets no row for it — the definition is absent, not a 403.
- Definition content (Lua `script`, named scopes, migrations) rides the row. This matches the exposure every wildcard-`read` role already has; it is a documented decision, not an oversight. The rows are **unfiltered by the role's `visible_tags`** — the gate is permission arithmetic on the row id, not a field mask. The discovery endpoint is the pre-masked view: `App::Discovery` cuts the fields the role cannot see and the named actions it does not grant, so agents and SDK clients read schemas from `GET /Api/iam/apps/:slug/discovery`, not from this registry. **For app credentials, the registry is a strict subset of discovery.** Discovery is the authoritative source for an app's schema, and the registry never shows more than it: discovery walks the composition children of a reached doctype into its `doctypes` map under the same per-level chain rule the document enforcer applies (`EnforcerSupport.chain_reaches?`, the chain gate's own deny-branch arithmetic), while the gate applies strict line arithmetic on the row id and does not walk the tree.

The frontend consumes this unchanged: `DoctypeRegistry` lists `core.DocType` and `buildNavModel` lists `core.Domain` — both now resolve for scoped roles, so granted doctypes render their pages and appear in the nav.

### Configure sections

The `/Configure/*` shell is gated per section. Each top-level section has one key, and a role opens any section whose key it holds. The table lives in `frontend/src/lib/configure/sections.ts`; the shell load, the sidebar, the command palette, and the per-section route guards all read it.

| Section | Key | Surfaces |
|---|---|---|
| `domains` | `update core.DocType` | Domains, doctypes, views, grants, builder drafts |
| `apps` | `update app.App` | App registration, credentials, deployments |
| `access` | `update iam.Roles` | Roles, assignments, accounts |
| `currencies` | `update core.Currency` | The currency catalogue |
| `audit` | `read *.*` | The global audit log (the backend's global mode requires wildcard read, see `src/audit/list.cr`) |
| `platform` | `read *.*` | System settings, indexes, maintenance, artifacts (each item may add its own key) |

The shell redirects to `/` only when the role holds **no** section. A typed URL under a section the role lacks answers `403` (the section's own `+layout.ts` guard). Before F04-01 the shell required `update core.DocType` for every page, so "let this person manage roles" also granted "change every doctype schema".

**Access steward recipe.** A role that manages access but no schema holds:

| Line | Why |
|---|---|
| `create` / `update` / `delete` / `read` on `iam.Roles` | Edit roles and their grants |
| `read` / `update` on `iam.Account` | Assign roles to accounts |
| `read core.DocType` | The role editor renders the doctype registry (metadata read, no schema write) |
| `read core.Domain` | The role editor filters the registry to published domains |

The two metadata reads expose definition content to the steward — the same exposure every wildcard-`read` role already has (see the metadata gate above). They grant no write on `core.DocType`, so the steward cannot change a schema.

### Named-action conventions

The grammar admits arbitrary named actions alongside the four reserved ones (`read`, `create`, `update`, `delete`). Two subsystem-level conventions are codified as named actions the doctype author opts into by declaring them in the doctype's `actions` map (or, for IAM, by referencing them in route gates). Both reuse the existing permission line shape — no grammar extension was added for them.

| Action | Declared on | Semantics |
|---|---|---|
| `publish_artifact` | any doctype whose attachments may be exposed to the internet (e.g. `cms.Asset`) | Authorises minting a permanent artifact grant against an owner row whose `{domain}.{Doctype}` matches the permission's `on`, scoped to `doc_id`. A doctype that does not declare the action has no publishable attachments — the default. See [`doc/backend/artifact.md`](artifact.md) for the artifact subsystem. |
| `provision_credentials` | `iam.Account` | Authorises the operator credential-bootstrap routes: `POST /Api/iam/accounts/:id/temporary-password`, `POST /Api/iam/accounts/:id/invite`, and `GET /Api/iam/accounts/credential-states`. These routes mint and email credentials — the most sensitive surface in the identity domain. The routes require a plain browser session and apply `RoleAuthority.target_account_ceiling_denial`, so the target account's current role ceiling must not exceed the caller's level. See [`doc/backend/iam.md`](iam.md) → `Facet::IAM::Invite`. |
| `manage_sessions` | `iam.Account` | Authorises the operator session-administration routes: `GET /Api/iam/accounts/:id/sessions`, `DELETE /Api/iam/accounts/:id/sessions/:session_id`, and `DELETE /Api/iam/accounts/:id/sessions`. These list and revoke another account's browser and app sessions. The routes require a plain browser session and apply `RoleAuthority.target_account_ceiling_denial`. See [`doc/backend/iam.md`](iam.md) → `Facet::IAM::RedisSession`. |

A role must declare `publish_artifact` on the leaf doctype to mint permanent grants for that doctype's owner rows; `read` alone is insufficient. A role must declare `provision_credentials` on `iam.Account` to operate the credential-bootstrap routes, and `manage_sessions` on `iam.Account` to operate the session-administration routes; the seeded `admin` role covers both through its `*` on `*.*` wildcard — any other role needs an explicit permission line.

The role editor surfaces route-gated actions from a static table in the frontend — `ROUTE_GATED_ACTIONS` in `frontend/src/lib/components/features/admin/rbacModel.ts` — because a doctype definition cannot carry them: a declared action must export a Lua function of the same name (`src/doctype/script_validator.cr`) and would become callable as a document action. Extend that table when a new route-gated action is introduced.

A second family of named actions lives on the wildcard target `*.*` and gates the transversal operator surfaces — artifacts belong to no domain, so no doctype-scoped line can express them. Each operator surface requires an unrestricted wildcard result (`CanResult::All`) and no app-grant ceiling (`app_grant.nil?`), through `AuthContext#operator_authorized?`. A scoped wildcard line answers `Scoped` and is denied, and an app-scoped identity carrying the wildcard action is denied by the ceiling:

| Action | Semantics |
|---|---|
| `revoke *.*` | Revokes any artifact grant through `DELETE /Api/core/artifacts/grants/:gid` (the publisher privilege on the owner document is checked first and stays publisher-scoped). |
| `download *.*` | Downloads any artifact through the download gateway's operator path when provenance denies — the bytes behind the `read *.*` artifact listing. Does not ride on `read *.*`; field view tags stay meaningful inside document views. See [`artifact.md`](artifact.md) → Download gateway. |
| `purge *.*` | Force deletes an artifact (`DELETE /Api/Artifacts/:id`) — the audited security deletion. See [`artifact.md`](artifact.md) → Force delete. |

**App-facing roles must not hold `provision_credentials`, `mfa_disable`, `manage_sessions`, or any of the operator actions above.** An app JWT carries an elected role (`POST /OAuth/authorize` — see [`app-system.md`](app-system.md)). A role that an external app can elect must not include these actions: with `provision_credentials` the app could mint temporary passwords and invite links over the API, with `mfa_disable` it could strip an account's second factor, with `manage_sessions` it could terminate another account's live sessions, and with `revoke`/`download`/`purge *.*` it could revoke URLs, read bytes, or destroy artifacts across every domain. Keep all six actions on human-operator roles only. The seeded roles already comply — the production seed gives only `admin` the covering `*` on `*.*` wildcard; no other seeded role declares any of them.

### Spec pattern

Every spec that calls a document service passes `AuthContext.system` explicitly. This keeps the bypass intent visible and makes it easy to write RBAC-specific specs that pass `AuthContext.authenticated(...)` with a test role instead:

```crystal
# Existing spec — full bypass
result = Facet::Document::Create.call(db, domain, doctype, body, Facet::RBAC::AuthContext.system)

# New RBAC spec — scoped access. The doctype must declare the `mine` named
# scope for the enforcer to resolve the alias.
perm = Facet::RBAC::Permission.new(
  action: "update", domain: "crm", path: ["Project"], scope: "$mine"
)
role = Facet::RBAC::ActiveRole.new(
  role_id: "self_editor", visible_tags: Set{"default"}, permissions: [perm]
)
ctx = Facet::RBAC::AuthContext.authenticated("account_1", role)
result = Facet::Document::Update.call(db, domain, doctype, doc_id, patch, ctx)
```

## Authoring-time validation

`RBAC::Validator` runs at document-create/update time and rejects malformed authorization definitions hard (fail closed, never a silent empty set):

- **`validate_permissions`** — invoked from `Document::Create.call` and `Document::Update.call` for `iam.Roles` documents. Checks path format, wildcard path rules, and that any named-scope alias resolves to a scope declared on the leaf doctype definition (fetched via `Doctype::DefinitionStore`). A nested sidecar target cannot carry a named scope: the nested route cannot identify the target unambiguously or enforce that scope, so the validator rejects it before alias resolution. This also covers a leaf that names both a sidecar and a composition child. Other paths resolve against `perm.domain` + `perm.path.last`. Unknown aliases or unregistered doctypes are rejected at authoring time. Runtime also refuses a stored scoped grant when every matching grant names the nested sidecar path; host-prefix grants keep their existing behavior. A wildcard target `*.*` cannot carry a named scope (a wildcard names no doctype to resolve the alias against); absent `scope` or `$all` stays valid. `except` entries are validated at parse time (`Permission.from_json`) and surface here as per-line errors.
- **`validate_named_scopes`** — invoked from `Doctype::Create.call` and `Doctype::Update.call`. For each named scope on the doctype, checks that `where` field names exist on the doctype (or are the reserved `$parent_id`/`$doc_id` tokens), that the operator is in `Util::PredicateCompiler.allowed_operators` for the field, and that every value shape passes the shared `serves?` matrix: a `$<context_set>` value carries `eq`/`ne`/`match`/`starts_with` on a scalar field, `eq`/`contains`/`overlaps` on an `array` field, and `eq` only on a collection reference; `$self`/`$organizational_unit` carry the text family only; an `in` array serves text scalars, enums, and single-value references under `in` alone; a literal refuses `between` (one bind cannot express two bounds) and a scalar under `in`. `$<context_set>` references must resolve to context sets declared in the same domain.
- **`validate_context_set_definitions`** — invoked from `Document::Create.call` and `Document::Update.call` for `core.Domain` documents. Checks: (1) each context set's `select` field and `where` keys are SQL-safe identifiers matching `^[a-z_][a-z0-9_]*$` or `^[a-z][a-zA-Z0-9]*$` (or the reserved `$parent_id`/`$doc_id` tokens) — these are interpolated into `content->>'field'` / `projections.id` SQL expressions at resolution time and are a SQL-injection vector otherwise; (2) the dependency DAG declared in `core.Domain.context_sets` is acyclic; (3) each `where` predicate passes the same value-grammar and operator-vs-field-type checks as named scopes (field-level checks run against the `from` doctype definition when it is fetchable).
- **`scoped_create_warnings`** — the scoped-create lint. A permission line whose action is the literal `create` and whose scope is non-empty is legal — the scope is an intent channel that a Lua create hook (`ctx.actor.scope`) or a Crystal create gate reads — but the enforcer never applies it at create time (no row exists). The lint returns one warning per such line; it is advisory and never blocks the write (an error would break the intent-channel lines the seeded roles rely on). It surfaces on `Domain::Check` for the `iam` domain (`:rbac` category, one warning per line, prefixed with the role id). The `$all` sentinel collapses to unrestricted at parse time and never warns; wildcard actions are ignored; malformed lines are skipped (they are `validate_permissions` errors).

## Role authority (IAM writes and the app service identity)

Every caller-controlled write on `iam.Account`, `iam.Roles`, `iam.RoleTemplate`, and `app.App` — document create, update, and delete, named actions, and rollback transitions — passes through one transition API: `RBAC::RoleAuthority.authorize_transition(db, operation, domain, doc_type, previous, resulting, auth_context)`. It returns a `403` `ServiceError` with structured details, or `nil` when the transition is allowed. The guard runs after normalization and structural validation, is independent of route-level `skip_authorization`, and only the System principal bypasses it (System is the repair path; Preview keeps its existing draft-domain bypass).

Rules (fail closed — a missing or malformed value denies the Real write):

- **The elected active role is the caller authority.** Roles never merge; a caller holding admin and editor has only the elected role's authority.
- **Caller level** — read from the elected role's `level` (0–100, required on the role definition). `nil` level → deny.
- **Account assignment** — every role in the final `roles` array must exist, be live, and have `level ≤ caller level`; `default_role`, when present, must be a member of `roles`. **Same-level lateral assignment is allowed by decision**: a caller may assign an existing role at or below its level even when that role holds permissions the caller does not.
- **Target protection** — a caller cannot update, delete, or action an account whose current ceiling (highest assigned role level) is above its level, nor a role whose current level is above it. A narrowing-only PATCH is still a write; this blocks the `admin.level 100 → 30` lowering attack before any assignment check. The same ceiling gates the operator credential routes (`temporary-password`, `invite`, `credential-states`) through `RoleAuthority.target_account_ceiling_denial`: a caller below the target account's ceiling answers `403`.
- **Anonymous role protection** — `iam.Roles.anonymous` (matched by its immutable `name`, so a re-create or rewrite cannot change the identity) is writable only by a caller at `TOP_LEVEL` (100): create, update, delete, named action, and rollback all check the `previous` and `resulting` content. The role keeps `level: 0`; the gate is a write ceiling, not granted authority. A role-template ceiling treats the anonymous role as level 100, so a lower caller cannot edit a template that the anonymous role references. `RoleAuthority.anonymous_write_denial` applies the same gate on preflight paths that write under System for a Real caller (portable import, package install). System and Preview still bypass.
- **Role authoring** — the resulting level must not exceed the caller level; every resulting permission line must be implied by a line from the previous role or the caller's role (`Permission#implied_by?`); new visible tags must sit inside the union of previous and caller tags **per entry** (a resulting `(key, tag)` is covered when a baseline entry whose key matches the resulting key — prefix-match, like `on` — carries the tag, or the wildcard tag); the assistant power pair (assistant channel + budget) must be implied by ONE baseline, never a merge of two (no channels is the narrowest state; unlimited budget is broader than every numeric budget — the assistant channel rides the `connectivity` list, so the same containment covers a widening from `[]` to a channel-carrying list); and any unrecognized role-power field the write adds or changes is denied. `name` and `description` are safe metadata. The known power fields are `name description level permissions visible_tags connectivity assistant_token_budget template_refs derived_from` (`KNOWN_ROLE_FIELDS`).
- **Role-template authoring** — a template write is allowed iff the caller could have made each resulting role write by hand: every template line must be implied by a caller line, the template's tags must be contained by the caller's, and the template's ceiling (the highest level among the composed roles that reference it) must not exceed the caller level. See Role templates and composition above.
- **App service identity** — an `app.App` write that lands a `service_role_id` mints a machine identity whose reach is `grant ∩ role`; the caller may not mint one beyond its own reach. The pinned role's level must not exceed the caller level, and every grant line must be implied by the caller's role (`Permission#implied_by?`). A public app (no `service_role_id`) carries no machine identity — its grants are a consent ceiling the authorizing user's own role bounds — so it is outside this check. App-scoped callers are bound by `App::FieldGuard` (they cannot write the authority-bearing fields) and are skipped. The key-issuance path re-checks the same rule (`RoleAuthority.authorize_app_service_identity`), so a caller cannot issue a key for a service identity above its own reach.
- **Assistant budget lock recovery** — the guard's baselines are the caller's elected role and the previous role content. When a caller writes its **own** active role, both baselines are that same role: a lowered `assistant_token_budget` becomes its own ceiling and no raise or clear can pass. The guard drops the target row from the budget baselines for a self-edit, so the budget is bounded by the caller's **other** roles (read from the account projection) instead. The bound is the widest other enabling role — `nil` (unlimited) when any of them is unlimited, otherwise their maximum budget, the same value `Assistant::Access.effective_budget` already enforces account-wide, so the restore cannot raise what the account may spend. A caller holding **no other role** (the sole-admin case) is unbounded: the raise and the clear both land, so the one-way ratchet has an API recovery path (F08-02). The self-edit exclusion covers the budget only — enabling the assistant channel on the caller's own role is still a widening and stays refused. The `iam.Roles` write permission, the caller level, and target protection still apply; the exclusion never extends to a role the caller does not elect. A caller whose other roles bound the budget below what it needs still has System as the repair path, or direct SQL repair of `assistant_token_budget` — but the SQL fix alone does not take effect: the process role cache serves the old budget until eviction, and eviction happens only on `fanout:iam.Roles:*` events (`IAM::RoleStore`, `Event::Subscriber::RoleCache`) — a denied write emits no event. Land one successful content-changing PATCH on the role (any field, for example `description`) to evict the cache. Reads past `cache.staleness_ttl_s` (default 300 s) reload the row anyway; `0` disables that bound.

`Permission#implied_by?(holder)` is pure conservative arithmetic (in `src/rbac/permission.cr`): holder action `*` or exact equality; the new `on` reach contained by the holder reach (wildcard and prefix semantics); every holder `except` entry intersecting the new reach also excluded by the new line; scope containment (unrestricted holder implies any scope; otherwise the new alias set is non-empty and contained). Unsupported or uncertain shapes return `false`.

## Field-level visibility (recursive)

`RBAC::FieldVisibility` is the one schema walker behind every field-tag question:

- **Reads** — `mask_content` (via `ReadEnforcer`) omits invisible fields at every nesting level: object `properties`, array `items`, dictionary `dictionary_value`. If a parent is invisible, the whole subtree is invisible. Unknown content keys are omitted for Real principals (fail closed against historical or junk fields); System and Preview see content raw.
- **Writes** — `WriteEnforcer.authorize_field_writes(definition, submitted, auth_context)` walks the caller-submitted body (full document on create, patch on update) and refuses (`403`, naming the content path) every write into an invisible field. An explicit `null` is a write. The guard runs on the raw caller body before any format validation, on create and update alike — a caller whose role cannot see a field never learns the field's type contract from a 422. Trusted lifecycle work — defaults, computed fields, replication, hooks — may still populate invisible fields.
- **Transitions** — `WriteEnforcer.authorize_field_changes(definition, before, after, auth_context)` compares two content states and refuses transitions that land inside invisible fields. Path resolution is shape-aware (`Doctype::FieldPath` in `src/doctype/field_path.cr`), so a change that lands as a member sub-path — a money `value`, a dictionary key, a secret marker member, any segment below a free-form shape — is judged by the field or descriptor that owns it, at every level of the descent; an invisible owner or descriptor refuses the transition. A path that does not resolve against the definition stays out of the guard (doctype validation rejects unknown writes, and a transition guard must not block a rollback on historical junk). `Document::Action` runs the guard on the final diff before persistence (action arguments are not document fields, but the resulting content diff is subject to the same refusal); the refusal writes a `field_write_denied` `iam.LoginEvent` (see [`iam.md`](iam.md) → Seed Doctypes). `Audit::Rollback` runs it on the actual current-versus-replayed transition — not the selected mutation's own diff — for both document and cluster rollback (the cluster preflight refuses the whole undo on one invisible transition).

Visibility semantics (identical on every surface): System and Preview see every field; a Real caller with the wildcard tag `*` sees every field; otherwise a field is visible when all of its tags (`field_def.tags || ["default"]`) sit in the active role's `visible_tags`.

## Role documents (`iam.Roles`)

The `level` field is required on create (integer 0–100, no default). Write responses present role content through the shared presenter (`Document::Presenter`), so a masked caller never receives invisible fields back from a create/update/action/rollback response — the same shape a masked GET returns.

**`template_refs` and `derived_from`.** `template_refs` (array of string, default `[]`) names the role templates the role follows — non-empty means the role is composed (see Role templates and composition below). `derived_from` (object, server-written only) records the refs a now-custom role came from, each template's revision at detach time, and the detach actor/time. Both are known role-power fields (`KNOWN_ROLE_FIELDS`); neither is safe metadata.

**The `name` grammar is `^[a-z][a-z0-9_]*$`.** The seed definition's field pattern (`data/seeds/iam.Roles/definition.yml`) enforces it at write time: one lowercase letter first, then lowercase letters, digits, and underscores. No hyphens. A role name is an identifier, not a URL segment — the account's `roles` array stores `iam.Roles.<name>`, and login resolves it with an exact id match. The identifier family uses underscores everywhere: role names, RBAC context-set names (`^[a-z_][a-z0-9_]*$`), and child relationship names (`Doctype::Validation`). URL-facing names are the split: `core.Domain.name` (`^[a-z][a-z0-9\-]*$`) and `app.App.slug` (`^[a-z0-9][a-z0-9-]*$`) allow hyphens because they appear in paths. The split is deliberate.

**Permissions and connectivity are two layers.** Permissions decide what a role may reach inside the application — the doctypes, actions, and scopes enforcement consults on every call. The `connectivity` field (array of string, closed vocabulary `mcp` / `webhook` / `api` / `assistant`, default `[]`) decides which **programmatic doors** the role may open at all: MCP agents (consent + refresh), outbound webhook authoring and delivery, API-key issuance and verification, and the workspace + per-app assistant. An empty list is a browser-only role — the core application and hosted apps; browser sessions and delegated OAuth app tokens are never gated by the field. Every channel gate reads the live role content (fail closed on a missing or malformed list) and the system bypass stays unrestricted. Enforcement is per channel: API keys die on their next request, MCP sessions at the next refresh, webhook deliveries at the next event, the assistant per request — derive, never mark.

## Role templates and composition

**Files:** `src/rbac/role_composition.cr`, `src/rbac/template_merge.cr`, `src/rbac/role_template_impact.cr`, `src/document/role_template_propagation.cr`, `data/seeds/iam.RoleTemplate/`.

A role is in one of two modes:

- **Composed** — `template_refs` is non-empty. The role follows one or more **role templates** (`iam.RoleTemplate`); its `permissions` and `visible_tags` are the server's merge of the templates'.
- **Custom** — `template_refs` is empty. The role holds hand-authored rights, as every role did before templates.

Enforcement never sees a template. Rights stay materialized on the role document; the request path, the role cache, and the one-active-role rule are unchanged. What changes is **who writes `permissions`**: on a composed role, the server does.

### `iam.RoleTemplate`

Aggregate root `iam.RoleTemplate.<name>` (the `name` field's `^[a-z][a-z0-9_]*$` pattern; the `update` hook refuses a PATCH that carries `name`). Fields: `name`, `label`, `description`, `permissions` (same line shape as a role's), `visible_tags` (same map shape as a role's), and an optional `source` object (`{package, version}`) written by the portable-domain import when the template lands from a bundle (see Package lineage below). A template carries no `level`, `connectivity`, or `assistant_token_budget` — those are role powers. A template is never assigned to an account and references no other template.

### Write semantics (`RBAC::RoleComposition.normalize`)

Runs on every `iam.Roles` create/update **before** `RoleAuthority`, so authority judges the content that will land, and every surface (UI, API, MCP, assistant) gets the same rule.

| Incoming write on the role | Result |
|---|---|
| `template_refs` non-empty | Composed. Repeated refs collapse to their first occurrence before the merge, and the stored refs are deduplicated. The server merges the templates into `permissions` + `visible_tags`; clears `derived_from`. If the role was custom, its lines are replaced |
| `permissions` and/or `visible_tags` on a **composed** role | **Becomes custom.** Stores the submitted content; sets `template_refs: []`; fills `derived_from` from the previous refs |
| `template_refs: []` on a composed role | Explicit detach: becomes custom, keeps the current materialized rights, fills `derived_from` |
| Both `template_refs` and rights in one write | `422 ambiguous_composition` |
| `name`, `description`, `level`, `connectivity`, `assistant_token_budget` | Mode unchanged |
| Unknown ref | `422 unknown_template` |

`derived_from` is server-written only (`{refs, revisions, detached_at, detached_by}`); a client value is ignored. A PATCH that mentions `derived_from` — a whole-document echo, or an explicit `null` — keeps the stored provenance, and a mention-only PATCH stays a no-op. On create the client value is dropped. `KNOWN_ROLE_FIELDS` carries `template_refs` and `derived_from`; neither joins `SAFE_ROLE_FIELDS`.

### Merge (`RBAC::TemplateMerge.merge`)

Pure function of the template contents, in `template_refs` order:

- **permissions** — concatenate the lines, then fold. Lines with the same `action` / `on` / `except` fold their scopes into one line (OR semantics — the enforcer ORs every matching line of the active role). An unrestricted line (`$all` / absent scope) collapses the folded line to unrestricted. Exact duplicates collapse to one line.
- **visible_tags** — per-key set union.

The frontend ports the same function to `rbacModel.ts` (`mergeTemplates()`); both are specced against the shared fixture set in `spec/fixtures/rbac/template_merge/`.

### Propagation

A template update runs in one transaction: the `iam.RoleTemplate` mutation is written, then every live role whose `template_refs` contains the template is re-merged and written as an `iam.Roles` mutation with `cause_parent` bound to the template mutation (shared `cause_trace`). The normal `fanout:iam.Roles:*` eviction then runs per role, so active sessions and app tokens pick up the change like any role edit. Fan-out is synchronous. The re-merge is a normal `iam.Roles` write of the same `template_refs`; `normalize` re-derives the rights from the (already-updated) template content.

### Authority for template writes

`RoleAuthority.authorize_transition` covers `iam.RoleTemplate`. A template write is allowed iff the caller could have made each resulting role write by hand: every template line must be `implied_by?` a caller line, and the template's tags must be contained by the caller's. The template's **ceiling** — the highest `level` among the composed roles that reference it — gates the write too: a caller below the ceiling cannot edit the template, because the edit would widen a role above the caller.

### Deletion

Deleting a referenced template answers `409 template_in_use` with the role list. The client resolves the conflict with normal role writes, then deletes the template:

- **Detach and delete** — every referencing role gets a `{template_refs: []}` write. Each role becomes custom and keeps its materialized rights.
- **Remove from roles and delete** — each role drops the deleted template's name from its refs. A role with refs left sends the remaining refs as its `template_refs` write; the compose path re-merges its rights from the remaining templates. A role with no ref left sends the empty merge as an explicit rights write (`permissions: []`, `visible_tags` at the fail-closed default); it becomes custom with no rights, and `derived_from` records where its rights came from.

The API has no resolution flag. A plain `template_refs` write keeps one meaning everywhere (compose when non-empty, detach when empty); the remove resolution is the refs write or the rights write, chosen by what remains.

**The reference check serializes with composition.** A role write and a template delete share a transaction-scoped advisory lock keyed on the template name (`RoleComposition.lock_template`). The delete takes the template row lock first, then the advisory lock, then re-checks `referencing_roles` inside the delete transaction — so a role that commits a reference while the delete waits is seen, and the delete answers `409`. A role create or update takes the advisory lock before it reads the template (`lock_and_verify_templates`), so it cannot commit a reference to a template a concurrent delete is removing; a template deleted between the pre-transaction `normalize` and the write fails the create/update with `422 unknown_template`.

### Impact preview

`POST /Api/iam/RoleTemplate/:name/impact` with the proposed content (dry run, no write) answers, per affected role: lines added/removed, visible tags added/removed, member count, and whether the change widens the role. The body resolves as a JSON merge patch over the stored template (`Document::Update.merge_patch` — missing keys keep the stored content, `null` removes a key), the same semantics the save's PATCH applies, so the preview reports exactly the change the save would land: a permissions-only proposal never reports the tags removed, and `visible_tags: null` previews the removal. The editor calls it before save. The save's ceiling gates the preview too (`RBAC::RoleAuthority.impact_denial`): a template whose ceiling exceeds the caller level answers `403` with the same refusal the save produces, so the dry run never discloses the composed roles' content to a caller who could not save the template.

### Dangling paths

A template line can outlive its doctype (a domain uninstalled). The line stays inert. `Domain::Check` emits a `:rbac` warning `dangling_template_path` listing it. The check runs only when the checked domain is `iam`; it scans all live `iam.RoleTemplate` rows.

### Package lineage (`source`)

The `source` stamp records the lineage of a template that landed from a portable-domain bundle (see [`portable-domains.md`](portable-domains.md) → Role templates):

- `package` names the lineage — the bundle's `source_domain`, read before any `--into` renaming (the lineage is the bundle, not the landing name).
- `version` is the content hash of the template content — the first 12 hex chars of the SHA-256 of the canonical JSON. Same content gives the same version.

A template authored in the app has no `source`. The import gate refuses a bundled template whose name is held by a foreign lineage or by a hand-authored template, and refuses a merge whose stored hash version no longer matches the current content (`422 template_modified` — the template was hand-edited since the last import; the dev watcher's sync overrides the refusal, because the folder is the authority there). On a merge the import refreshes `version` and keeps `package`. A `source` value carried inside a bundle is always ignored — lineage is decided by the bundle that lands the row, never by a value riding in it.

Propagation driven by an import runs under `RBAC::AuthContext.system` — the bypass tier the CLI operates under — so an import-driven re-merge never fails because the operator's own level sits below the template ceiling. Every propagated role write binds `cause_parent` to the template mutation, whose root cause names the import (`role_template_import`), so the audit chain reads "this role changed because the bundle landed".

The package install's suggested roles ride the same bypass tier (the write runs as `system:package`), but a real caller cannot mint a role above their own reach: the install verifies every ticked role's declared level against the caller's level before anything writes, and refuses `403` in the standard `RoleAuthority` message shape (see [`packages.md`](packages.md) → Install service).

## Key design decisions

- **One active role per request, roles never merge.** The effective permission set is exactly one role's permission map. Cross-role scope reconciliation has no non-surprising answer and is deliberately absent.
- **Trusted bypass tier.** `ContextResolver`, `AccountLoader`, raw `Client.fetch_projection`/`fetch_content`, and `Principal::System` bypass RBAC entirely.
- **AuthContext unifies identity and authorization.** The same token carries the caller's ID (used for mutation logging) and their role's permission map (used for enforcement). There is no separate `actioner_id` parameter — it's derived from `auth_context.account_id`.
- **Enforcement lives inside the document services, not in the HTTP layer.** Every caller (HTTP, migration, background job, console) hits the enforcer. The HTTP layer only constructs the `AuthContext`; it doesn't contain authorization logic.
- **Context set scope resolution is lazy and memoized** per request per domain, so repeated references within a single request see a consistent snapshot.
- **Named scope alias expansion happens at enforcement time, never persisted.** `Permission#to_h` preserves the alias verbatim. Redefining a named scope's `where` propagates to all roles that reference it on the next enforcement.
- **Roles cannot author custom query predicates.** A permission's `scope` is either `$all` or references a named scope declared on the doctype. This is the Rails named-scope discipline: the doctype author declares the predicates once; role authors pick from a catalogue.
- **Field tag visibility is per-doctype and tag-intersection-based**: a field is visible when all of its tags are in the role's effective `visible_tags` set for the field's doctype (the union of every map entry whose key matches; untagged fields carry the implicit `default` tag). A declared map **replaces** the fail-closed default `{"*.*": ["default"]}` — it never merges with it. Tags are free strings; `{"*.*": ["*"]}` is the admin escape hatch.
- **A role is composed or custom, never both.** `template_refs` non-empty means composed (the server writes `permissions`/`visible_tags`); empty means custom. Editing a composed role's rights turns it custom and records provenance in `derived_from`. Enforcement never sees a template — rights stay materialized on the role document.
- **A role's `name` is immutable after creation.** The `iam.Roles` document id is `iam.Roles.<name>` (`aggregate_root: true`) — the dotted form the account's `roles` reference array stores and login resolves with an exact id match (`IAM::Helpers`). A rename would desync the id from the name, so the `update` hook (`data/seeds/iam.Roles/script.lua`) refuses any PATCH that carries `name`; re-create the role under the new name instead. The same rule applies to `app.App`'s `slug`. The name grammar is the underscore-identifier set — see Role documents above.
- **Scope validation at authoring time is a hard error** — unknown context set references, unknown named-scope aliases, and out-of-domain references are rejected at doctype creation/update time, never a silent empty set.
