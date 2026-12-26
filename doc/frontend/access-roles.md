# Access roles and role templates

The role administration surface at `/Configure/access/roles` (list) and `/Configure/access/roles/{id}` (role page). Roles are application-global `iam.Roles` documents: grants are per-doctype permission lines, members are `iam.Account.roles` assignments, and the role powers (connectivity channels, assistant token budget) are fields on the role document itself. Role templates are `iam.RoleTemplate` documents — a named bundle of permission lines and visible-field tags that composed roles follow. The backend contract lives in `doc/backend/rbac.md` → Role templates.

**Routes:**

- `/Configure/access/roles` — roles list; one row per role (name, description, level, mode, member count); opens the role page; hosts the new-role dialog; a legacy `?role={name}` param redirects to that role's page
- `/Configure/access/roles/{id}` — the role page: details (level, description, connectivity channels, assistant token budget), the grants matrix, and the members section on one surface; `{id}` is the qualified role document id `iam.Roles.{name}`
- `/Configure/access/roles/{id}/details`, `/members`, `/grants` — the former tab routes; the `[id]` layout redirects each to the role page
- `/Configure/access/templates` — template list and editor

**Source files:**

- `frontend/src/routes/Configure/access/roles/+page.svelte` — roles list; row-per-role table, the new-role dialog, and the per-role member counts
- `frontend/src/routes/Configure/access/roles/[id]/+page.svelte` — the role page (details form, grants editor, members)
- `frontend/src/routes/Configure/access/roles/[id]/+layout.ts` — redirects the retired tab routes to the role page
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

`RbacEditor` renders the role picker (with the mode badge in each option), the member count, and the shared matrix. The picker is optional — `hidePicker` removes it for hosts that render their own switcher; such a host drives the switch through the `switchRole` instance method, so both confirm flows stay in one place. Draft domains and their doctypes are excluded from the tree: a draft's doctype shape is not authoritative until published. The host owns persistence — the editor issues no writes itself:

| Callback                          | Contract                                                                                                                                                                                                                                  |
| --------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `onsave(role, payload)`           | `payload.template_refs` = composed save (the server re-merges); `payload.permissions` + `visible_tags` = custom save (a composed role detaches). `visible_tags` is an RFC 7386 merge patch: a removed entry travels as an explicit `null` |
| `onnew()`                         | Open the host's new-role dialog. Omitted on the role page — creation starts on the roles list, and the button hides when no handler is passed                                                                                             |
| `ondelete(role)`                  | Delete the role (refused while accounts hold it)                                                                                                                                                                                          |
| `onsavetemplate(payload, rights)` | Save-as-template; `payload.follow` also makes the role follow the new template. After a follow save the editor re-baselines from the refreshed role — a queued composition is dropped (the host write overwrote it server-side)           |
| `onBeforeRoleSwitch(next)`        | Asked before a switch leaves the current role; return `false` to cancel. The role page confirms there when its details form holds unsaved edits — the editor then runs its own rights-dirty confirm                                       |

### Composed mode

The built-from strip lists one chip per template, each with a colour dot (`templateDotColor` — stable per template name; the same dots mark origin in the matrix). Chips are added through the picker drawer and removed with a confirm; a composition change saves `template_refs` alone and never detaches. The drawer refetches the template list when it opens (`onTemplatePickerOpen`), so a template created after page load appears without a reload.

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

`NewRoleDialog` runs in two steps. Step 1: name, level, description. Step 2 — **Start from**: **Templates** (the default when the host passes templates), **Empty**, or **Copy of** an existing role. Templates mode shows the merged preview of the picked templates. The dialog calls `onopen` when it opens, so the host can refresh the template list — a template created after page load must appear in step 2 without a reload (the roles list page refetches there). `oncreate(name, description, level, start)` receives the start payload:

| `start.mode` | Payload                              | Result                           |
| ------------ | ------------------------------------ | -------------------------------- |
| `templates`  | `refs` — the picked template names   | A composed role                  |
| `empty`      | —                                    | A custom role                    |
| `copy`       | `sourceRole` — an existing role name | A custom role with copied rights |

## Role page

`/Configure/access/roles/{id}` holds everything about one role on a single surface — three chapter sections (Details, Grants, Members) with a sticky chapter rail on the right, the same chapter pattern as the Settings page (`ChapterNav` plus a scroll-spy). Below 900px the rail becomes a horizontal strip on top. The page header carries a badge with the role's committed level next to the switcher. The role switcher is a Select in the page header: picking another role runs the editor's switch flow (both dirty confirms) and navigates the URL; every section re-loads for that role. A denied confirm reverts the Select to the committed role.

The seeded `anonymous` role renders a callout under the header (see `data/seeds/iam.Roles/documents.yml`): requests without a credential run under it, so its read grants are the public API surface, and deleting the role turns unauthenticated access off (401).

**Details** edits the mutable role fields across three stacked cards. General holds the immutable name (a dashed locked box — the Lua update hook refuses a `name` patch), `level` (integer 0–100, required, with a `/ 100` input adornment), and `description` with a character count. Connectivity renders one toggle card per channel of the closed vocabulary (`api`, `mcp`, `webhook`, `assistant`). The assistant token budget card renders only while the assistant channel is selected — deselecting the channel leaves the stored budget untouched (the save patch omits the field). The cap input takes the exact integer or a compact shorthand (`5k`, `5m`, `5b` — case-insensitive, optional one-decimal fraction like `16.7k`); the per-day hint abbreviates in the same notation. The role `name` is unique and immutable. The save PATCHes only these power fields — never `permissions` or `visible_tags` — so it can never detach a composed role (the backend counts a rights write by key presence, `RBAC::RoleComposition.write_intent`). While the form holds edits, a sticky bar at the bottom of the chapter carries the Unsaved-changes note and the Discard / Save buttons; Discard stays enabled whenever edits exist, Save additionally requires valid level and (when visible) budget. Per-doctype tag entries are not edited here at all: the matrix below owns every tag.

**Grants** embeds `RbacEditor` with its picker hidden (see Roles editor above). The `*.*` baseline entry of `visible_tags` is the "All doctypes" row of the matrix; per-doctype entries are the per-card chip rows.

**Members** lists the accounts holding the role and adds or removes them — the same add-picker and member rows the assignments matrix uses; writes go through `iam.Account.roles`, never the role document. The editor's member count reflects changes immediately (the page shares one account load).

Tag writes on the matrix follow the backend union rule (`RBAC::RoleAuthority.tag_errors`): a new tag must sit in the union of the caller's own tags and the role's previous tags for that key. The editor mirrors the rule client-side against the active role's map (`getVisibleTagsMap()` in `frontend/src/lib/permissions.svelte.ts`, helpers in `frontend/src/lib/iam/roleTags.ts`) for inline errors before save; the backend re-checks on save and its structured denial details land in the editor's error line.

## Unsaved-edits guard

While a role surface holds unsaved edits, the shared unsaved-edits registry (`frontend/src/lib/unsavedEdits.ts`) arms the browser's leave dialog for close and refresh. The registry holds several gates at once and answers when ANY is dirty: on the role page the details form and the grants editor each register their own gate. The editor's role-picker switch asks the host first (`onBeforeRoleSwitch` — the page confirms when its details form is dirty) and then runs its own rights-dirty confirm. The editors' own flows (discard, delete) keep their dedicated confirms.

## New-role defaults

A role created through `NewRoleDialog` carries no `connectivity` value, so the definition default `[]` applies: the role is browser-only (no MCP, webhook, API, or assistant) until channels are enabled on the role page. The mode badge makes that state visible: the role reads Custom from creation, and the grants matrix starts fail-closed.
