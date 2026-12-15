# Access roles and role templates

The role administration surface at `/Configure/access/roles` and the role-template surface at `/Configure/access/templates`. Roles are application-global `iam.Roles` documents: grants are per-doctype permission lines, members are `iam.Account.roles` assignments, and the role powers (connectivity channels, assistant token budget) are fields on the role document itself. Role templates are `iam.RoleTemplate` documents — a named bundle of permission lines and visible-field tags that composed roles follow. The backend contract lives in `doc/backend/rbac.md` → Role templates.

**Routes:**

- `/Configure/access/roles?role={name}` — roles list with the grants editor; `?role=` deep-links a selection
- `/Configure/access/roles/{id}` — detail layout with the Details / Members / Grants tabs; `{id}` is the qualified role document id `iam.Roles.{name}`
- `/Configure/access/roles/{id}/details` — mutable role fields (level, description, powers, baseline field tags)
- `/Configure/access/roles/{id}/grants` — per-doctype permissions for one role
- `/Configure/access/roles/{id}/members` — accounts holding the role
- `/Configure/access/templates` — template list and editor

**Source files:**

- `frontend/src/routes/Configure/access/roles/+page.svelte` — roles list; hosts the editor, the new-role dialog, and the per-role member counts
- `frontend/src/routes/Configure/access/roles/[id]/+layout.svelte` — detail tab layout
- `frontend/src/routes/Configure/access/roles/[id]/details/+page.svelte` — Details tab
- `frontend/src/routes/Configure/access/roles/[id]/grants/+page.svelte` — Grants tab
- `frontend/src/routes/Configure/access/templates/+page.svelte` — template list; hosts the template editor and the impact / delete / create flows
- `frontend/src/lib/components/features/admin/RbacEditor.svelte` — the roles grants editor (composed and custom modes)
- `frontend/src/lib/components/features/admin/TemplateEditor.svelte` — the template grants editor
- `frontend/src/lib/components/features/admin/RbacMatrix.svelte` — the shared per-doctype matrix (search, filters, domain accordion, tag rows)
- `frontend/src/lib/components/features/admin/RbacScopeSelect.svelte` — one scope-picker cell
- `frontend/src/lib/components/features/admin/RbacTagChips.svelte` — one visible-field chip row
- `frontend/src/lib/components/features/admin/TemplatePickerDrawer.svelte` — the add-template drawer on a composed role
- `frontend/src/lib/components/features/admin/TemplateImpactDialog.svelte` — the pre-save impact preview for a used template
- `frontend/src/lib/components/features/admin/TemplateDeleteDialog.svelte` — the two delete resolutions for an in-use template
- `frontend/src/lib/components/features/admin/TemplateCompareDialog.svelte` — the template diff for a detached custom role
- `frontend/src/lib/components/features/admin/NewTemplateDialog.svelte` — template creation (templates page and Save-as-template)
- `frontend/src/lib/components/features/admin/NewRoleDialog.svelte` — role creation dialog (identity, then start)
- `frontend/src/lib/components/features/admin/rbacModel.ts` — tree build, editor-state load/serialize, role content shape
- `frontend/src/lib/components/features/admin/roleTemplates.ts` — the merge, diff, and origin helpers
- `frontend/src/lib/iam/roleTemplateApi.ts` — the impact dry-run client
- `frontend/src/lib/iam/content.ts` — shared `iam.Roles` content types and the `CONNECTIVITY_CHANNELS` vocabulary
- `frontend/src/lib/iam/roleTags.ts` — the `visible_tags` map helpers
- `frontend/src/lib/iam/roleBudget.ts`, `frontend/src/lib/iam/roleLevel.ts` — budget and level form helpers
- `frontend/src/lib/unsavedEdits.ts` — the shared unsaved-edits gate (tab navigation + `beforeunload`)

## Role modes

A role is in one of two modes. The mode is derived from the document — there is no separate field:

| Mode     | When                         | Rights                                                                                                                              |
| -------- | ---------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| Composed | `template_refs` is non-empty | The server merges the templates and writes `permissions` + `visible_tags`. The client never writes these fields on a composed role. |
| Custom   | `template_refs` is empty     | Hand-authored rights. A custom role may carry `derived_from` — the templates it came from before a detach.                          |

The write rule: a rights write on a composed role detaches it. The server stores the submitted rights, empties `template_refs`, and fills `derived_from`. A composition write (`template_refs` alone) re-merges server-side. Both field groups in one write is a `422`.

## Roles editor

`RbacEditor` renders the role picker (with the mode badge in each option), the member count with its Manage link, the read-only powers strip, and the shared matrix. Draft domains and their doctypes are excluded from the tree: a draft's doctype shape is not authoritative until published. The host owns persistence — the editor issues no writes itself:

| Callback                          | Contract                                                                                                                                                                                                                        |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `onsave(role, payload)`           | `payload.template_refs` = composed save (the server re-merges); `payload.permissions` + `visible_tags` = custom save (a composed role detaches). `visible_tags` is an RFC 7386 merge patch: a removed entry travels as an explicit `null` |
| `onnew()`                         | Open the host's new-role dialog                                                                                                                                                                                                 |
| `ondelete(role)`                  | Delete the role (refused while accounts hold it)                                                                                                                                                                                |
| `onsavetemplate(payload, rights)` | Save-as-template; `payload.follow` also makes the role follow the new template. After a follow save the editor re-baselines from the refreshed role — a queued composition is dropped (the host write overwrote it server-side) |

### Composed mode

The built-from strip lists one chip per template, each with a colour dot (`templateDotColor` — stable per template name; the same dots mark origin in the matrix). Chips are added through the picker drawer and removed with a confirm; a composition change saves `template_refs` alone and never detaches.

The matrix renders origin dots: every scope value and tag carries the dots of the templates that contribute it, and a tooltip names them.

Touching a right (a scope picker or a tag) opens the amber detach bar: the role keeps its current rights but stops receiving template updates. Cancel returns; confirm switches the editor to a custom draft — the badge reads `Custom · unsaved`, Save reads "Save as custom role", and the save payload becomes the rights. Discard returns to the composed role.

### Custom mode with provenance

A custom role that came from templates shows a provenance strip: the source templates, the detach date, and the actor. When a source template changed after the detach (the host compares `derived_from.revisions` with the live template versions through `templateMidByName`), the strip shows a warning with two actions: Compare (`TemplateCompareDialog`) and Rebuild. Rebuild confirms first — the custom rights, committed or unsaved, are replaced by the merged template rights — then saves `template_refs` at once (the server re-merges); nothing unsaved lingers for the leave gate to discard. A custom role with no history shows a single "Build from templates" link instead.

### Visible fields

`visible_tags` is a map keyed by doctype path — `{"*.*": ["default"], "hr.Employee": ["salary"]}`; entries only add, and a key matches by prefix like the `on` grammar (see `doc/backend/rbac.md`). The matrix renders:

- an **All doctypes** baseline row for the `*.*` entry;
- a **Visible fields** chip row per doctype card for concrete entries. Removing the last chip sends an explicit `null` for the key: the save is an RFC 7386 merge patch, so an omitted key would keep the stored entry.

When the role-template list cannot load, the page stays usable. The editor runs with an empty template set, and a warn banner names the cause: a missing `read iam.RoleTemplate` grant, or a transient load error. In this state `RbacEditor` gets `templatesUnavailable` and hides the rights counts, the add-template picker, the build-from strip, and the Rebuild action. A missing grant also hides the Templates link in the page header and the Role templates row in the ACCESS sidebar group. A composed role cannot show its merged rights — its grants render without origin dots.

## Grants matrix

`RbacMatrix` is the shared per-doctype surface used by both editors. It owns the search box, the Expand/Collapse and **Show granted only** toolbar, the domain accordion, and the tag rows. The host owns the state: `grants` (the per-doctype scope selections), `visibleTags` (the map), and the write callbacks (`onSet`, `onSetBaselineTags`, `onSetDoctypeTags`). Passing `origins` / `tagOrigins` (from `mergeTemplates`) switches the matrix into composed mode: origin dots render and `onInterceptEdit` fires instead of a mutation. `resetKey` re-derives the accordion defaults when the host switches role or template.

The grants prop is named `grants`, not `state` — a prop named `state` shadows the `$state` rune in Svelte 5.

## Template editor and templates page

`TemplateEditor` is the same matrix in template mode: no level, connectivity, budget, or members. The host owns `label` and the required `description` (the concern and its justification); the matrix edits `permissions` and `visible_tags`. `onsave` returns `false` when the host defers the write (the impact flow) — the editor stays dirty and does not resync.

The templates page lists the templates in a nav column (label, source, rights count, used-by roles and members) and hosts the editor plus three flows. The page is reachable two ways: the Role templates row in the ACCESS sidebar group (the row and its command-palette twin render only when the active role holds `read iam.RoleTemplate`), and the Templates button in the roles page header.

- **Impact** — a save on a template that composed roles follow calls `fetchTemplateImpact` with the proposed content and opens `TemplateImpactDialog`: per role, the lines added and removed, the tags added and removed, the member count, and a widens marker. Confirm issues the template write; the server re-merges every referencing role in the same transaction.
- **Delete** — deleting a referenced template opens `TemplateDeleteDialog` with two resolutions: **detach** every referencing role (each keeps its current rights, `template_refs: []`), or **remove** the template from them — each role drops the ref: refs that remain go out as the `template_refs` write (the server re-merges from them), and a role with no ref left gets the empty merge as an explicit rights write (`templateRemovalWrite` in `roleTemplates.ts`). The host writes each role, then deletes the template.
- **Create** — `NewTemplateDialog`: name (`^[a-z][a-z0-9_]*$`, unique, immutable), label, description. The host passes the template names it already knows (`existingNames`); a name the list already has shows an inline error under the field, and the backend unique check stays the authority. On the roles editor it gains the _and make this role follow it_ option (`allowFollow`), which composes the role from the new template.

## Template helpers

`roleTemplates.ts` ports the backend merge (`RBAC::TemplateMerge`) and the impact arithmetic. Both sides run against the shared fixture set `spec/fixtures/rbac/template_merge/`:

| Export                                   | Purpose                                                                                                                  |
| ---------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `mergeTemplates(templates, refs)`        | The folded permission lines, the per-key tag union, and the `lineOrigins` / `tagOrigins` maps that drive the origin dots |
| `diffPermissionLines(current, proposed)` | Lines added, lines removed, and how many proposed lines widen (not implied by any current line)                          |
| `impliedBy(line, holder)`                | Conservative port of `RBAC::Permission#implied_by?`                                                                      |
| `formatPermissionLine(p)`                | One-line human rendering for the diff lists                                                                              |
| `templateDotColor(name)`                 | The stable dot colour for a template name                                                                                |
| `effectiveScopeOf(p)`                    | The line's scope with `$all` collapsed                                                                                   |

`roleTemplateApi.ts` holds `fetchTemplateImpact(name, content)` — `POST /Api/iam/RoleTemplate/:name/impact`, a dry run that needs the same `update iam.RoleTemplate` grant as the save itself, and the save's ceiling too: a template referenced by a composed role above the caller's level answers `403`.

## New-role dialog

`NewRoleDialog` runs in two steps. Step 1: name, level, description. Step 2 — **Start from**: **Templates** (the default when the host passes templates), **Empty**, or **Copy of** an existing role. Templates mode shows the merged preview of the picked templates. `oncreate(name, description, level, start)` receives the start payload:

| `start.mode` | Payload                              | Result                           |
| ------------ | ------------------------------------ | -------------------------------- |
| `templates`  | `refs` — the picked template names   | A composed role                  |
| `empty`      | —                                    | A custom role                    |
| `copy`       | `sourceRole` — an existing role name | A custom role with copied rights |

## Details tab

Edits `level` (integer 0–100, required), `description`, the connectivity checkboxes, the assistant token budget, and the `*.*` baseline of `visible_tags`. Per-doctype tag entries pass through untouched — the page loads the full map and merges the edited baseline back on save. On a composed role the tags block renders read-only: its rights are server-derived, and a rights write here would silently detach it.

Tag writes follow the backend union rule (`RBAC::RoleAuthority.tag_errors`): a new tag must sit in the union of the caller's own tags and the role's previous tags for that key. The page mirrors the rule client-side against the active role's map (`getVisibleTagsMap()` in `frontend/src/lib/permissions.svelte.ts`, helpers in `frontend/src/lib/iam/roleTags.ts`) for inline errors before save; the backend re-checks on save and its structured denial details land in the error banner.

## Unsaved-edits guard

While the Details form or an editor holds unsaved edits, the shared unsaved-edits gate (`frontend/src/lib/unsavedEdits.ts`) guards two departures: a tab click in the detail layout confirms before navigating, and a `beforeunload` handler arms the browser's leave dialog for close and refresh. Same-tab clicks and modified clicks (new tab or window) are never intercepted. The editors' own flows (role-picker switch, discard, delete) keep their dedicated confirms.

## New-role defaults

A role created through `NewRoleDialog` carries no `connectivity` value, so the definition default `[]` applies: the role is browser-only (no MCP, webhook, API, or assistant) until channels are enabled on the Details tab. The strip makes that state visible: all four chips render struck-through.
