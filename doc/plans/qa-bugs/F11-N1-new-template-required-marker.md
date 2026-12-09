# F11-N1 — New-template dialog marks the wrong field as required

- **Severity:** low
- **Class:** form semantics (gate + hint + docs disagree)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/lib/components/features/admin/NewTemplateDialog.svelte:73-96, frontend/src/lib/components/features/admin/TemplateEditor.svelte:227-292, src/document/validation.cr:167-177`

## Reported problem

The new-template dialog marks the wrong field as required. Fill Name and Description, leave Label empty: Create stays disabled while the hint at Description reads "Description required". Fill Label: Create enables. The server accepts an empty description (`POST` with `description:""` → 201), yet the template editor's Save then refuses with the title "The description is required." The report expects the required marker to name the field that gates (Label), and create/edit to agree on whether description is required.

## Verification

Gate and hint disagree in the create dialog:

- The gate is `PATTERN.test(name.trim()) && label.trim().length > 0` (`frontend/src/lib/components/features/admin/NewTemplateDialog.svelte:75`). The Create button disables on `!valid` (`:171`). Label gates; description does not.
- The "required" marker sits on the Description label: `{m.common_description()} <span class="field-optional">{m.rbac_new_template_desc_required()}</span>` (`:147-151`). The message text is "required" (`frontend/messages/en.json:2484`), so the label reads "Description required". The Label field carries no marker and no error text (`:136-145`).

The server accepts an empty description:

- The create body always carries `description`: the dialog sends `description.trim()` (`:83`) and the page forwards it (`frontend/src/routes/Configure/access/templates/+page.svelte:367-373`).
- The backend required check is key-presence only: `field.required && !doc_keys.includes?(field_name)` → "is missing" (`src/document/validation.cr:167-177`). An empty string passes. An explicit `null` fails ("cannot be null", `:253-266`).
- The longtext type adds only optional `min`/`max`/`pattern` rules (`src/doctype/field_types/long_text_type.cr:5-12`; `src/doctype/field_definition.cr:63-74`, `:170-174`). The field declares none (`data/seeds/iam.RoleTemplate/definition.yml:25-29`). So `description: ""` → 201, as the report observed.
- Update validation skips the required check entirely (`src/document/validation.cr:120-126`, `check_required: false`). The server never refuses an empty description on edit either.

The editor refuses an empty description:

- Save disables on `!descriptionValid`, where `descriptionValid = description.trim().length > 0` (`frontend/src/lib/components/features/admin/TemplateEditor.svelte:227`, `:270`). The button tooltip is `m.rbac_template_desc_required_error()` (`:272`); the text is "The description is required." (`frontend/messages/en.json:2493`). The report's "refuses with title" is this disabled button plus tooltip.
- The docs side with the editor: `doc/frontend/access-roles.md:89` calls description "the required `description`". The backend schema marks it `required: true` (`data/seeds/iam.RoleTemplate/definition.yml:27`), but that means key presence, not non-empty text.

Neighbouring dialog: the new-ROLE dialog marks description "— optional" (`frontend/src/lib/components/features/admin/NewRoleDialog.svelte:255`; `frontend/messages/en.json:1334`). The two dialogs disagree with each other too.

## Veracity

CONFIRMED. The gate sits on Label (`:75`), the "required" hint sits on Description (`:147-151`), the server accepts an empty description on create, and the editor refuses to save one. Two details sharpen the report: the editor's refusal is a disabled Save button with a tooltip, not an error dialog; and the "description required" rule lives only in the frontend — the server checks key presence on create and skips the check on update.

## How to repeat

1. 🖎 Open `/Configure/access/templates` and choose "New template".
2. 🖎 Type a valid Name and a Description. Leave Label empty. Create stays disabled; the Description label reads "Description required".
3. 🖎 Type a Label. Create enables. Confirm. The template is created.
4. ⇄ `POST /Api/iam/RoleTemplate` with `{"name":"t_probe","label":"Probe","description":""}` returns 201.
5. 🖎 Select that template in the editor. Change any right and clear the Description. Save is disabled; the tooltip reads "The description is required."

## Fix options

1. **Align on "description required" (UI only).** Add a description gate to the create dialog next to the label gate, and put a required marker on both Label and Description. The editor and `doc/frontend/access-roles.md:89` already say required. No backend change, no risk to deployed instances. Trade-off: REST callers can still create a template with an empty description (201), because the server checks presence only.
2. **Align on "description optional" (UI + docs).** Move the required marker to Label, drop the editor's `descriptionValid` gate, and update `doc/frontend/access-roles.md:89`. Trade-off: reverses the documented design intent ("the concern and its justification"), and the schema's `required: true` (`data/seeds/iam.RoleTemplate/definition.yml:27`) keeps saying the opposite at the API level.
3. **Full server enforcement.** Option 1 plus a non-empty refusal in the backend (a Lua create check or a schema rule). Trade-off: deployed instances start refusing bodies they accept today; existing integrations and seed/bundle flows need a check. Highest risk.
4. **Hint placement only.** Move the "required" hint to Label and leave the gates as they are. Trade-off: smallest change, but create and edit still disagree — the core of the report survives.

**Recommendation:** Option 1 — one requiredness rule across dialog, editor, and docs, with no server behaviour change and no risk to existing data.
