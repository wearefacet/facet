# Document view — header and relation table

The document-view template renderer turns a `core.DocumentView` template tree into the body of a document show page. `DocumentViewTemplate.svelte` dispatches each node to its component. This doc covers the header surface, the relation table surface, and the fallback form's field list, plus the two rules the view surfaces share: reference-label rendering and malformed-column normalization.

## Source files

| File | Purpose |
|---|---|
| `frontend/src/lib/components/features/document-view/DvtHeader.svelte` | Show-page header: title, status chip, chips, subtitle, logo avatar |
| `frontend/src/lib/components/features/document-view/DvtHeader.stories.svelte` | Stories; the play functions are the component tests |
| `frontend/src/lib/components/features/document-view/DvtRelationTable.svelte` | `view: 'table'` relation renderer: column boundary, hydration pass, cells |
| `frontend/src/lib/components/features/document-view/DvtRelationTable.stories.svelte` | Stories; the play functions are the component tests |
| `frontend/src/lib/components/features/document-view/DvtField.svelte` | The canonical field row (label + value) on every template display surface |
| `frontend/src/lib/components/features/document-view/DvtField.stories.svelte` | Stories; the play functions are the component tests |
| `frontend/src/lib/components/features/document-view/DvtValue.stories.svelte` | Stories for the typed-value fallback: scalar and collection reference capsules, driver-less plain text |
| `frontend/src/lib/components/features/document-view/DocumentForm.svelte` | Document create/edit form; owns the fallback field list |
| `frontend/src/lib/table/Table.svelte` + `Table.stories.svelte` | The schema-aware table's `referenceCell` — one capsule per collection-reference element |
| `frontend/src/lib/template-resolve.ts` | Resolution helpers: `splitInterpolation`, `normalizeRelationColumns`, `leafReferenceColumn` |
| `frontend/src/lib/referenceLabel.ts` | Shared reference-label resolver over the driver |
| `frontend/src/lib/components/primitives/surfaces/documentIdentity.ts` | Pure identity derivations; `displayLabel` is the canonical label rule, `actorLine` is the peek drawer's actor rule |

## Reference-label rendering rule

A stored `reference` value is a URN (`crm.Supplier.01HXYZ…`) or a bare id. Surfaces render the target document's label. They never show the raw URN as a final state.

- **Show page and peek drawer.** The show page (`/[domain]/[doctype]/[id]`) and the peek drawer both wire their reference handler to the same `QuickViewHost` instance, so a reference capsule click — in a template display node, a fallback typed-value row, or a relation table cell — opens the target document in the **peek drawer**, not its show page. The drawer header carries the `Open full page` link (`m.doc_peek_open_aria`) for direct navigation, and `Enter` while the drawer is open follows the same link (`doc/frontend/shortcuts.md`).
- **Relation table, leaf reference column.** A column whose key is a single field declared as `reference` (`leafReferenceColumn`) renders a `Capsule` in the cell. The Capsule receives the `driver`, the stored value, and the field's declared target doctype. It hydrates its own label — the same component and states as a `$field` reference in `DvtField` and the schema-aware table. A click fires `onreferenceclick` with `{ domain, doctype, id }`. A blank value renders the em-dash blank. Without a `driver`, the cell falls back to the typed-cell path and shows the raw id.
- **Header subtitle, pure reference token.** `subtitle: "$supplier"` with a `reference`-typed field renders one hydrated `Capsule` inline. Click-through uses the header's `onreferenceclick` prop.
- **Header subtitle, mixed string.** `subtitle: "Supplied by $supplier"` resolves each `reference`-typed token to its label inline. Non-reference tokens interpolate as before. The labels come from the shared resolver; while a label loads, the id portion shows (Capsule's provisional behavior). When a token's target is a tombstone (`410`), the surviving label renders and a deleted marker (trash icon, tooltip) follows the subtitle text — the stale label never stands alone.
- **Header chips.** A chip bound to a `reference` field (scalar or collection) renders one neutral chip per stored token. The label comes from the shared resolver over the header's driver; while a label loads, the id portion shows; without a driver the stored token shows. A chip bound to a `money` field renders through the same `formatMoneyAmount` + `composeMoneyText` pair as the show page (`Money.svelte`), so one stored `{value, currency}` pair reads the same on every surface (the currency row's symbol, digits, and grouping drive it). A secret marker drops the chip, and any other object or array renders as JSON. A non-string `chips` entry is skipped by the renderer; the validator refuses it at the write door.
- **Relation table rows.** Every row is a click target. A `referenceField` names a reference column, and the row opens that target. A `filter`-source relation has no single reference field, so the row opens **its own document** (`<relation doctype>.<row id>`) — the peek then renders the doctype's `quickView` template, or the typed-value fallback rows below when it declares none. The row keeps its table semantics (implicit `role="row"`); the affordance rides `tabindex` and the Enter/Space handler, never a `role` override that would remove the row from the table's accessibility tree.
- **Typed-value fallback rows.** The show page and the peek drawer render one row per stored field when the doctype has no view template. Those rows go through `DvtValue`; with a `driver`, a `reference` field renders hydrated `Capsule`s (click-through wired to the surface's reference handler) instead of raw `domain.Type.id` tokens (B-132). A single value renders one capsule. A collection reference (a JSON array value) renders one capsule per token — `DvtValue` passes the same `referenceCell` snippet to `FieldValue` that the table passes (F10-F). Driver-less callers keep the plain-text rendering — the tokens joined with `', '`.
- **Schema-aware table cells.** The table's default cell renderer shares `FieldValue` and passes a `referenceCell` snippet, so a collection reference renders one `Capsule` per array element — each hydrates its own label through the shared show cache. A cell that joined the array into one comma-joined id fetched `/Api/<domain>/<Doctype>/<token,token>` and 404'd (the capsule's failed state) on every element; `FieldValue` now splits array values into tokens (`referenceTokens` in `cellKind.ts`) and renders one cell per token. An empty array renders the blank dash. The document-view surfaces hydrate collections the same way — `DvtValue` owns the same reference-cell snippet.
- **Dense `file` cells.** The show page renders a `file` value as a `FileArtifact` capsule labelled with the artifact's filename. The table and the grid render the dense `FileCell` instead: the filename when the artifact metadata is cached, the bare artifact id otherwise, with the id as the tooltip either way. Both surfaces pass `fetchArtifact` to `FieldValue` (defaulting to `resolveArtifact` in `lib/artifacts.ts`), which caches per artifact id (`artifactMetadataCache`) and shares one in-flight request, so a listing with many `file` cells reads one entry per distinct artifact. The grid renders a `file` column read-only — the peek drawer owns the edit.
- **Degradation.** The declared types come from the doctype definition (`def` prop). Without a definition or a driver, the subtitle interpolates plainly — the stored value shows. A dotted token (`$contact.name`) never hydrates as a reference; it interpolates.

### The shared resolver (`referenceLabel.ts`)

| Export | Contract |
|---|---|
| `referenceParts(value, qualifiedDoctype?)` | Splits a reference value into `{ domain, doctype, id }`. A qualified value parses on its own; a bare id pairs with the declared doctype. Returns `null` when neither source names a doctype. |
| `referenceLabel(driver, refId, qualifiedDoctype?)` | Resolves one referenced document to `{ label, deleted }`. The promise never rejects. |

The label rule mirrors `Capsule`: the backend-computed `meta.display_name` first, then the conventional content fields, then the id. The rule lives in `displayLabel` (`documentIdentity.ts`), and the resolver reuses it. A `410` tombstone resolves to `{ label: <surviving name>, deleted: true }` — the text surface then renders its failed marker. A failed fetch resolves to the stored value with `deleted: false` and drops the cache entry, so the next render retries.

The cache is a `WeakMap` keyed by driver. One driver instance exists per page load, so the cache is per-page: one fetch per distinct referenced document per page. Concurrent callers share one in-flight promise. The REST driver's `show()` also dedupes and TTL-caches by URL (`documentShowCache`), so repeated capsules for the same document cost one network fetch.

## Peek drawer actor line

The peek drawer identity block shows `Created by` / `Last updated by` from the document `meta` (`created_by` / `last_updated_by` — the `mutations.actioner_id` of the creating and the last-writing mutation). `actorLine` (`documentIdentity.ts`) applies the rule, the same one the Table and Grid actor cells follow:

| Stored id | Rendered label |
|---|---|
| `null` | No actor line |
| Bare account id (email or ULID) | The `iam.Account` display label, resolved in the background; the raw id while the label loads |
| Machine principal (`system`, `system:replication`, …) | The localized System label (`m.common_system`) |

A machine principal never renders a resolved label: the resolved-label map is keyed by every actor id the drawer sees, so the helper — not a raw map lookup — decides which label renders.

## Money display

Every display surface formats a stored `{ value, currency }` money pair the same way, through `formatMoneyAmount` + `composeMoneyText` (`primitives/data/format.ts`): `Money.svelte` (show page, table, value rows) and the `DvtHeader` money chip. The currency row's `symbol`, `digits`, and `grouping` drive the amount — the amount format does not follow the UI locale, and an unknown ticker renders the bare ticker with 2 digits.

A value whose magnitude rounds to zero renders without a sign: `-0.001` at 2 digits renders `€ 0.00`, not `€ -0.00`. The sign survives `Intl.NumberFormat` rounding, so the formatter drops it when the rounded magnitude is zero.

## Listing column headers

A saved `core.CollectionView` column stores `{ key, label?, width?, editable? }`, and `label` is optional. The view editor resolves `key → title` before it saves; a view written by REST, by an agent, or by an import stores the key alone. `ListView` applies one rule at render time so both doors show the same header (`resolveColumnLabel` in `lib/doctype/columnLabel.ts`):

`label ?? field.title ?? humanize(key)`

The field title comes from the already-loaded doctype definition. A key with no declared title, and a key of a removed field, humanize (`lost_reason` → `Lost Reason`) instead of printing the raw uppercased key.

## Editable relation rows

An editable `relation` node renders the child doctype's `form` template per row. Two lists exist: `rows` (the persisted children from the server) and the staged drafts owned by `relationDrafts` (`lib/doctype/relationDrafts.svelte.ts`). The body renders the drafts, so the section header counts the same list: the visible draft count in editable mode (tombstoned drafts excluded), and the loaded row count otherwise. A create form has no loaded rows, so the header count follows the rows the user adds before the parent document is saved.

## Malformed relation columns

The write doors refuse malformed relation columns at authoring time: `Document::Create` and `Document::Update` run the `Document::ViewTemplateGate` on every `core.DocumentView` write — the same `ViewTemplateValidator` pass the assistant tools run. Bare-string columns, keyless columns, and duplicate keys are the shapes the gate names. `:error` issues answer 422 with the issue list; `:warning` issues stay non-blocking (the assistant door reports them, `Doctype::Check` names them post-hoc, and duplicate keys are warnings). Rows stored before the gate existed can still carry malformed columns. `DvtRelationTable` normalizes the column list once at the render boundary with `normalizeRelationColumns`:

- A bare string column coerces to `{ key, label: humanized(key) }`.
- A column without a non-empty string `key` is dropped.
- Duplicate keys collapse to the first occurrence, so the each-block keys stay unique.

Every reader consumes the normalized list — headers, cells, hydration targets, and the toggle check. A malformed template then degrades to a working table instead of a render crash.

## Field visibility (B-176)

The backend read mask omits a tag-invisible field's key from `content` — there is no placeholder on the wire. Both display surfaces align on the client-side `fieldVisible` check (`permissions.svelte.ts`, the `visible_tags` rule):

- **Fallback form.** `DocumentForm.svelte` filters the field list — a masked field renders no input and no affordance (the write guard would refuse it with 403).
- **Template display path.** `DvtField.svelte` applies the same check: a field row bound to a masked field renders nothing at all — no label, no muted dash. Kanban card bodies ride the same component through `DocumentViewTemplate`. Without a definition on the props (or for interpolated values), the row renders as before; the check needs the field's declared tags.

No value leaks on either surface — the mask strips the value server-side; the client filter only removes the empty affordance.

## Fallback form field list

When the resolved `kind: form` view carries no template, `DocumentForm.svelte` renders the fallback form: one input per declared field that is editable. Four filters build the list — the form skips computed fields (`type: 'data'`), `read_only` fields, `replicate` fields, and tag-invisible fields (B-176: the RBAC `visible_tags` mask). The rule has no per-field opt-out; a `kind: form` view with a template is the way to control the list.

The fallback renders the fields in **alphabetical key order**. `parseFieldEntries` (`lib/doctype/types.ts`) sorts the definition's `fields` map by key before any consumer reads it, and the fallback loop renders in that array order. The declaration order is not recoverable from the payload: the definition is stored as `jsonb`, which does not preserve object key order (see `doc/backend/doctype-system.md` → Seeding, the `fields` map note). A `kind: form` template is the only way to control field order — the template renders its inputs in node order.

## Editing reference arrays and structured values

A container-shaped field needs a control that binds its declared shape. Two control families do that, and they exist on different surfaces:

| Field shape | Control | Surface | Bound value |
|---|---|---|---|
| `reference` with `collection: true` | `ReferenceListEditor` — removable `Capsule` chips over the stored token array, with an embedded picker as the add control | template path (`input` node) and fallback form | `string[]` of qualified ids |
| `array` whose `items` are `reference` | the same `ReferenceListEditor` (the item definition carries the target doctype and filter) | template path (auto `input` node, F10-N1) and fallback form | `string[]` of qualified ids |
| `object`, `array`, `dictionary` | `StructuredInput` — a JSON-text editor that parses the text and validates it against the field schema (`structuredSchema.ts`) | fallback form | the parsed structure, never the raw text |

**`input-list` edits strings only.** It renders `StringListEditor`, which produces string items, so the authoring validator refuses an `input-list` bound to an array-of-reference (`:error`) — the chip editor would store bare tokens and lose the label the read side hydrates. The repair is the auto `input` node: `resolveAutoInput` dispatches a `reference` field to `input-reference`, and it also accepts a reference-item `array` (F10-N1) — `DvtInputReference` renders `ReferenceListEditor` when the field is `collection: true` or an array-of-reference, with the target doctype and filter read from the item definition. A scalar `input-*` node bound to any container is still refused (`:error`) — the control it names produces a scalar, so the payload can never validate.

**Both chip editors key chips by index, never by value.** A stored array can repeat an entry, and the Builder preview seeds every array field with two identical sample items (`previewDocument`). Keying by value throws `each_key_duplicate` on such data; index keys render every chip and let each remove button splice its own row.

**No template node edits a free-form structured value.** The auto `input` node never binds `object` / `dictionary` / `data`, nor an `array` of scalars or objects — a reference-item `array` is the one array it binds (above). `resolveAutoInput` returns a `not-editable` verdict and `DvtInput` renders a diagnostic naming the wrapper. An `object` wrapper narrows the scope to the object's declared `properties` and edits its sub-fields with scalar `input` nodes; an `array` wrapper does the same per element. A `dictionary` field, and an `object` field that declares no `properties`, therefore has no template editor — the fallback form's `StructuredInput` is the only structured-value editor, so a doctype that must edit one of those fields from a form template needs a fallback form (no `kind: form` template) instead.

**Invalid structured input blocks the save.** While the text does not parse or does not match the schema, the last valid structure stays bound and a field-level error names the offending path. The widget reports each validity flip through `onvaliditychange`, and `handleSave` returns before the mutation until every structured text parses or is blank (B-118). The backend 422 stays the final guard.

**Invalid color text blocks the save too (F02-N1).** `ColorInput` commits only text that parses to the hex grammar the backend serves; invalid text stays in the box with a field-level error, and the widget reports each validity flip through `onvaliditychange` — the fallback form and the template path (`input-color` nodes) both feed the same gate map as the structured fields, and the banner names the offending fields. A blurred empty box restores the last committed color: the color field has no clear path, so an emptied box is an abandoned edit, never a cleared field.

**Two field types stay read-only in every form surface.** A computed (`data`) field is never editable — its value comes from Lua. A field whose declared type is not known (no type definition) binds no control, because no editor can produce a value the backend validates.

## Testing

The stories run as tests in the Storybook vitest project (`pnpm vitest run --project storybook <file>`).

- `DvtRelationTable.stories.svelte` covers a stored string-column template (humanized headers, rendered rows) and a reference column (hydrated Capsule label, click-through, em-dash blank, a dotted column beside it).
- `DvtHeader.stories.svelte` covers the pure-reference subtitle (Capsule + click-through), the mixed string (inline label), the no-driver fallback (plain interpolation), and the chips: a scalar reference chip and a collection reference chip (hydrated labels, no URN tokens), plus a money chip (`€ 12.50` — the show page's money pipeline, not the bare ticker, no `[object Object]`).
- `DvtRelation.stories.svelte` covers the editable section header count (`EditableHeaderCountsDrafts`): the count follows the staged drafts on add and on remove.
- `DvtValue.stories.svelte` covers the scalar reference capsule (B-132), the no-driver fallbacks (scalar and collection keep plain text), and the collection-reference capsules (one hydrated capsule per stored token).
- `DvtInputText.stories.svelte` covers the `any` JSON-text edit (F10-N2): an object value shows the read pipeline's JSON text, an edit parses back into the bag on commit, untouched text keeps the stored structure, scalar values keep the plain-text edit, and invalid JSON keeps the last valid structure with a field error.
- `DvtInput.stories.svelte` covers the auto-node dispatch (F10-N1): a reference-item `array` renders the multi-select `ReferenceListEditor` (hydrated chips, add picker), and removing a chip commits the shrunken token array back into the bag; the plain `array` / `object` / computed fields still render the not-editable diagnostic.
- `DocumentForm.stories.svelte` covers the fallback form's `any` JSON-text edit (F10-N2): an object value shows its JSON text, a valid edit stores the parsed object on Create, and invalid JSON blocks the save with the field error and the banner until the text is repaired.
- `DvtField.stories.svelte` covers the tag-mask alignment (F10-05): with `visible_tags` narrowed, the masked field renders no row (no label, no dash) while the visible field beside it renders as usual; with the field's tag held, the tagged field renders as usual.
- `Table.stories.svelte` covers the schema-aware collection-reference cell: one Capsule per element (the pre-fix comma-joined id fetched `/Api/<domain>/<Doctype>/<token,token>` and 404'd), plus the empty-array blank dash. It also covers the dense `file` cell (`FileCellResolvesFilename`): the label is the artifact filename, and the tooltip keeps the id. `Grid.stories.svelte` carries the same `file` cell assertion (`FileCellResolvesFilename`) for the grid surface.
