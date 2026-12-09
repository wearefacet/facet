# F11-N2 — Duplicate template name gives no signal until submit

- **Severity:** low
- **Class:** UX (silent disabled button)
- **Verdict:** PARTIAL
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/lib/components/features/admin/NewTemplateDialog.svelte:25-47, frontend/src/lib/components/features/admin/NewTemplateDialog.svelte:119-133, src/document/create.cr:474-482, src/document/create.cr:760-774`

## Reported problem

Duplicate template name refused silently: type an existing template's name into "New template" → Create is silently disabled; no inline "name already exists" message appears (only the static "Unique and immutable" hint). Expected: an inline duplicate-name error on typing or blur.

## Verification

The pre-submit gap is real. The dialog receives no template list — its props are `open`, `allowFollow`, `fromRoleLabel`, and `oncreate` (`frontend/src/lib/components/features/admin/NewTemplateDialog.svelte:25-47`) — and the templates page mounts it with only `open` and `oncreate` (`frontend/src/routes/Configure/access/templates/+page.svelte:466`). No code compares the typed name against known templates. While typing, the only feedback is the static helper "Lowercase letters, digits and underscores; starts with a letter. Unique and immutable." (`NewTemplateDialog.svelte:132`; `frontend/messages/en.json:2481`) and the pattern error (`:129-130`).

Two report claims do not hold:

- **Create is not disabled by the duplicate.** The button disables on `!valid || submitting` (`:171`), and `valid` is the name pattern plus a non-empty label (`:75`). A duplicate name that matches the pattern leaves Create enabled. The disabled state in the repro comes from the empty Label — the F11-N1 gate — not from a duplicate check.
- **The refusal on submit is not silent.** The name field is `unique: true` (`data/seeds/iam.RoleTemplate/definition.yml:13`). `UniqueConstraint.check` runs during create validation (`src/document/create.cr:474-482`; the call sequence starts at `:258-262`) and produces 422 "Document validation failed" with the detail "must be unique, but value '<name>' already exists" (`src/document/unique_constraint.cr:69-74`). The named-id resolver adds a second guard later in the pipeline, 409 "RoleTemplate '<name>' already exists" (`src/document/create.cr:742-743`, `:760-774`; invoked at `:837-841`). The page maps the failure to a banner object (`frontend/src/routes/Configure/access/templates/+page.svelte:377-380`), and the dialog renders the message and its details under the form (`NewTemplateDialog.svelte:177-188`).

## Veracity

PARTIAL. The reported UX gap holds: nothing tells the user that a name is taken before they submit. The reported mechanism does not: Create is not disabled by the duplicate (an empty Label disables it — see F11-N1), and a submitted duplicate produces a visible, named refusal in the dialog. A user who types a duplicate and sees a disabled Create cannot tell why; that confusion belongs to F11-N1.

## How to repeat

1. 🖎 Open `/Configure/access/templates` and choose "New template".
2. 🖎 Type an existing template's name in Name and leave Label empty. Create is disabled. The cause is the empty Label, not the name.
3. 🖎 Type a Label. Create enables. Confirm.
4. 🖎 The dialog shows the refusal under the form: "Document validation failed" with "name — must be unique, but value '<name>' already exists".

## Fix options

1. **Inline duplicate check.** Pass the known template names into the dialog (the page already holds the list, `frontend/src/routes/Configure/access/templates/+page.svelte:51`) and show an error hint under Name on typing or blur, in the style of the existing pattern error (`NewTemplateDialog.svelte:129-133`). Trade-off: the client list can fall behind the server; the submit-time refusal stays the authority.
2. **Helper-text swap.** When the typed name matches a known template, swap the helper line under Name to "this name is already in use". Trade-off: no error styling; the same out-of-date-list caveat applies.
3. **Do nothing.** The submit refusal already names the value in the dialog. Trade-off: the user learns the conflict one step later than expected.

**Recommendation:** Option 1 — it reuses the existing error-hint pattern, and the backend refusal stays the single authority.
