# Plan — Role templates (a role as the live sum of its concerns)

Status: **draft — design agreed, no code written.** Verified against the
tree on 2026-12-06. This plan extends
[`../backend/rbac.md`](../backend/rbac.md) (role documents, role
authority, authoring validation) and
[`../frontend/access-roles.md`](../frontend/access-roles.md) (the roles
admin surface).

---

## 1. Summary

A role is in one of two modes:

- **Composed** — the role follows one or more **role templates**. Its
  rights are the union of its templates' rights. A template edit updates
  every composed role that references it, automatically.
- **Custom** — the role holds hand-authored rights, as every role does
  today.

The rule between the two: **editing a composed role's rights turns it
into a custom role.** The role keeps its current rights, stops following
its templates, and records which templates it came from. The user is
told before this happens.

Templates are not bound to domains. An admin can author them in the app.
A marketplace package can ship them; the import records the package as
the template's `source`.

Enforcement never sees a template. Rights stay materialized on the role
document; the request path, the role cache, and the one-active-role rule
stay as they are. What changes is **who writes `permissions`**: on a
composed role, the server does.

## 2. Current state

| Concern | Today | Where |
|---|---|---|
| Role document | `iam.Roles`: `name` (immutable), `level`, `description`, `permissions`, `visible_tags`, `connectivity`, `assistant_token_budget` | `data/seeds/iam.Roles/` |
| Permission grammar | `{action, on, scope[], except[]}`; `scope` is an OR of named scopes; `$all` collapses to unrestricted; enforcement ORs every matching line of the active role | `src/rbac/permission.cr` |
| Field visibility | role-global `visible_tags`; a field is visible iff all its `view` tags are in the set; `*` sees everything | `src/rbac/field_visibility.cr`, `src/rbac/active_role.cr` |
| Role authority | caller level ceiling, target protection, `Permission#implied_by?` per line, tag containment, closed `KNOWN_ROLE_FIELDS` | `src/rbac/role_authority.cr` |
| Causal audit | `cause_parent` / `cause_trace` on mutations | `src/mutation/provenance.cr` |
| Grants editor | per-doctype cards (READ / CREATE / UPDATE / DELETE + custom actions) projected from the lines | `RbacEditor.svelte`, `rbacModel.ts` |

## 3. Prerequisite — per-doctype field visibility

### 3.1 Shape

`visible_tags` changes from an array to a map keyed by doctype path. Keys
use the `on` grammar: `*.*`, `domain.*`, `domain.Doctype`,
`domain.Doctype.Child`.

```yaml
visible_tags:
  "*.*":          [default]
  "hr.Employee":  [salary, personal]
  "crm.*":        [finance]
```

Effective tags for a doctype = the **union** of every entry whose key
matches it (prefix-match, like `on`). Entries only add. The admin
wildcard is `{"*.*": ["*"]}`.

### 3.2 Migration

One shape only. A data migration rewrites every `iam.Roles` document
`visible_tags: [..]` → `{"*.*": [..]}`. Seeds and fixtures are rewritten
in the same commit.

### 3.3 Code changes

| Site | Change |
|---|---|
| `ActiveRole` | `visible_tags : Set` → `tags_for(domain, path) : Set(String)`, memoized per doctype; `wildcard_tags?` reads the `*.*` entry |
| `FieldVisibility.field_visible?` | takes the target doctype |
| `RoleAuthority` tag containment | per entry: each resulting `(key, tag)` must be covered by previous ∪ caller tags for that key (a caller entry on `*.*` or `crm.*` covers `crm.Deal`) |
| `iam.Roles` definition | `visible_tags` becomes an object field (map of string arrays) |
| Read/list/aggregate/artifact/discover/token paths | ~34 files reference `visible_tags`; most go through `FieldVisibility` and only need the doctype passed |
| Grants editor | a "Visible fields" control in each doctype card plus one "All doctypes" baseline (§8.2) |

Ships as its own slice (phase 0).

## 4. Model

### 4.1 `iam.RoleTemplate` (new seed doctype)

Aggregate root `iam.RoleTemplate.<name>`; the Lua hook refuses a PATCH
that carries `name`.

| Field | Type | Rules |
|---|---|---|
| `name` | string | required, unique, `^[a-z][a-z0-9_]*$`, immutable |
| `label` | string | required, display name ("Sales rep") |
| `description` | longtext | required — the concern and its justification |
| `permissions` | array of object | same line shape as `iam.Roles.permissions` |
| `visible_tags` | map | same shape as the role field (§3) |
| `source` | object | optional, set by the package importer: `{package, version}` |

A template carries no `level`, `connectivity`, or
`assistant_token_budget` — those are role powers. A template is never
assigned to an account. A template references no other template.

### 4.2 `iam.Roles` additions

| Field | Type | Meaning |
|---|---|---|
| `template_refs` | array of string | Ordered template names. **Non-empty ⇒ composed.** Empty ⇒ custom |
| `derived_from` | object or null | Custom roles only: `{refs, revisions, detached_at, detached_by}` — provenance after a detach |

The mode is derived from `template_refs`. `revisions` stores each
template's document version at detach time, so the UI can show
"templates changed since".

On a composed role, `permissions` and `visible_tags` are **derived**:
the server writes them, the client never does (§5).

## 5. Write semantics (server-enforced)

A normalization step, `RBAC::RoleComposition.normalize`, runs on every
`iam.Roles` create/update **before** `RoleAuthority`, so authority judges
the content that will land, and every surface (UI, API, MCP, assistant)
gets the same rule.

| Incoming write on the role | Result |
|---|---|
| `template_refs` non-empty | Composed. Server merges the templates (§6) into `permissions` + `visible_tags`; clears `derived_from`. If the role was custom, its lines are replaced |
| `permissions` and/or `visible_tags` on a **composed** role | **Becomes custom.** Stores the submitted content; sets `template_refs: []`; fills `derived_from` from the previous refs |
| `template_refs: []` on a composed role | Explicit detach: becomes custom, keeps the current materialized rights, fills `derived_from` |
| Both `template_refs` and rights in one write | `422 ambiguous_composition` |
| `name`, `description`, `level`, `connectivity`, `assistant_token_budget` | Mode unchanged |
| Unknown ref | `422 unknown_template` |

`KNOWN_ROLE_FIELDS` gains `template_refs` and `derived_from`; neither
joins `SAFE_ROLE_FIELDS`. `derived_from` is server-written only; a client
value is ignored.

## 6. Merge

Pure function `RBAC::TemplateMerge.merge(templates) : {permissions, visible_tags}`:

- `permissions` — concatenate lines in `template_refs` order, drop exact
  duplicates (same `action`, `on`, sorted `scope`, sorted `except`).
  Enforcement ORs lines, so: `$all` wins over any named scope, two
  scoped lines OR their scopes, `None` contributes nothing.
- Tidy pass (same semantics): lines with identical `action`/`on`/`except`
  fold their scopes into one line; any `$all` collapses the folded line
  to unrestricted.
- `visible_tags` — per-key set union.

The frontend ports the same function to `rbacModel.ts`
(`mergeTemplates()`), also returning each line's origin template(s) for
the editor. Both are specced against one shared fixture set
(`spec/fixtures/rbac/template_merge/*.json`).

## 7. Propagation

### 7.1 Mechanics

A template update or delete runs in one transaction:

1. Write the `iam.RoleTemplate` mutation.
2. Load every live role whose `template_refs` contains the template.
3. Re-merge each and write an `iam.Roles` mutation with
   `cause_parent` = the template mutation (shared `cause_trace`).
4. The normal `fanout:iam.Roles:*` eviction runs per role, so active
   sessions and app tokens pick up the change like any role edit.

Fan-out is synchronous.

### 7.2 Authority for template writes

A template write is allowed iff the caller could have made each
resulting role write by hand. `RoleAuthority.authorize_transition`
covers `iam.RoleTemplate` and:

- checks every template line is `implied_by?` a caller line, and tags
  are contained;
- computes the template's **ceiling** = max `level` of the composed
  roles that reference it; denies when ceiling > caller level;
- runs the role-authoring check for each propagated role write; any
  denial aborts the whole transaction.

### 7.3 Impact preview

`POST /Api/iam/RoleTemplate/<name>/impact` with the proposed content
(dry run, no write). Answers, per affected role: lines added, lines
removed, scopes widened/narrowed, visible tags added/removed, member
count. The editor calls it before save (§8.4).

When the impact widens any role, the template write requires a
`reason`, stored on the mutation and carried through the causal chain.

### 7.4 Template deletion

Deleting a referenced template answers `409 template_in_use` with the
role list. The client offers two resolutions, each a normal write:

- **Detach and delete** — every referencing role becomes custom with its
  current rights, then the template is deleted.
- **Remove from roles and delete** — the ref is removed and the roles
  re-merge without it, then the template is deleted.

### 7.5 Dangling paths

A template line can outlive its doctype (domain uninstalled). The line
stays inert. `Domain::Check` emits a `:rbac` warning
`dangling_template_path` listing it.

## 8. UI/UX

All in `frontend/src/lib/components/features/admin/`, gold/amber system.

### 8.1 Roles page — header

```
Role  [ Salesmanager ▾ ]   ◆ Composed      1 member · Manage members   Details  Save  Discard  Delete
connectivity  mcp webhook api assistant   budget: unlimited

┌ Built from ─────────────────────────────────────────────────────────────┐
│  ● Sales rep  ✕    ● Sales manager  ✕    ● Employee basics  ✕   + Add   │
│  Updates automatically when these templates change.            Detach ⋯ │
└─────────────────────────────────────────────────────────────────────────┘
```

- Mode badge on the role and inside the role selector options:
  `◆ Composed` (gold) / `Custom` (neutral).
- Each chip has a colour dot; the same dots mark origin in the matrix.
- Custom role that came from templates:

```
┌ Custom role ────────────────────────────────────────────────────────────┐
│  Derived from Sales rep + Employee basics · detached 3 Dec by Yacine    │
│  ⚠ Sales rep changed since.          Compare   Rebuild from templates   │
└─────────────────────────────────────────────────────────────────────────┘
```

  `Rebuild from templates` previews the diff and warns that custom
  changes are discarded.
- A custom role with no history shows a single `+ Build from templates`
  link in the same slot.

### 8.2 Roles page — matrix

- Composed mode: every cell shows the effective value with the origin
  dot(s). Hover: "All — from Sales manager (Sales rep gives $mine)".
- The global `visible_tags` row is replaced by:
  - an **All doctypes** row under the filter (the `*.*` entry);
  - a **Visible fields** chip control in each doctype card, showing which
    fields each tag unlocks on hover.
- `Show granted only` toggle next to Expand/Collapse all; the `1 / 5`
  domain counters stay.
- **Editing a composed role.** Controls stay clickable. The first change
  opens an inline amber bar above the matrix:

```
┌──────────────────────────────────────────────────────────────────────────┐
│ ◆ This role follows 3 templates. Changing a permission makes it a custom │
│   role: it keeps its current rights but stops receiving template updates.│
│                                   [ Cancel ]  [ Make custom & edit ]     │
└──────────────────────────────────────────────────────────────────────────┘
```

  After confirming, the badge reads `Custom · unsaved`, Save reads
  `Save as custom role`, and Discard returns to the composed role.
  Changing the composition (chips) never triggers the bar.

### 8.3 Template picker (drawer from `+ Add`)

- Search; groups: **Created here**, **From packages** (by `source`).
- Each row: label, description (two lines), `14 rights`, `used by 3 roles`.
- Ticking a template shows a live diff against the current role:
  `+12 rights · 3 widened · 0 removed`, expandable per doctype.
- Removing a chip opens a small confirm popover listing what narrows.

### 8.4 Templates page — `/Configure/access/templates`

- List: label, description, source, rights count, used by N roles / M
  members.
- Editor: `RbacEditor` in `mode="template"` — same matrix, no level,
  connectivity, budget, or members; description required.
- Save on a used template opens the **impact dialog** (§7.3):

```
Saving "Sales rep" updates 3 roles · 14 members
  Role             Members   Change
  sales_rep        9         + crm.Deal delete ($mine)        ▲ widens
  sales_manager    4         no change (already All)
  field_sales      1         + crm.Deal delete ($mine)        ▲ widens
Reason (required when rights widen) [______________________]
                                        [ Cancel ]  [ Save & update roles ]
```

- Delete opens the two-choice dialog from §7.4.

### 8.5 New role dialog

Step 1: name, level, description. Step 2 — **Start from**:

- **Templates** (default when templates exist): multi-select with the
  merged preview → creates a composed role.
- **Empty** → custom.
- **Copy of** an existing role → custom.

### 8.6 Save as template

On a custom role: `⋯ → Save as template`. Creates a template from the
role's current rights, with an option **"and make this role follow it"**
— the role becomes composed from that single template.

## 9. Compliance

| Audit question | Answer source |
|---|---|
| Why does this role hold right X? | Origin template + its `description` |
| What is this role made of? | `template_refs` (composed) or `derived_from` (custom) |
| Who widened this role, and why? | The role mutation → `cause_parent` → template mutation (actor, `reason`) |
| What would a template edit change? | The impact endpoint / dialog, before save |

## 10. Phases

0. **Per-doctype visibility.** §3: migration, `ActiveRole`,
   `FieldVisibility`, `RoleAuthority`, seeds/fixtures, grants editor
   control. `make check` green.
1. **Template doctype.** Seed + Lua hook, `Validator` dispatch,
   `RoleAuthority` line/tag checks, `TemplateMerge` + shared fixtures.
2. **Composition.** `RoleComposition.normalize`, new role fields,
   propagation with causal mutations, ceiling, impact endpoint, delete
   flows, `dangling_template_path` check.
3. **Frontend — roles page.** Mode badge, Built-from strip, origin dots,
   detach bar, picker drawer, rebuild/compare, new-role step 2.
4. **Frontend — templates page.** List, template-mode editor, impact
   dialog, save-as-template.
5. **Finalize.** `make test`, `bin/ameba`, `pnpm check`; docs in
   `backend/rbac.md` and `frontend/access-roles.md`; retire this plan.
