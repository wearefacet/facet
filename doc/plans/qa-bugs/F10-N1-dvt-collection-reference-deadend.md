# F10-N1 — No DVT form node can bind a collection-reference field (authoring dead-end)

- **Severity:** medium (yellow)
- **Class:** unsatisfiable authoring rules (affinity checks point at each other)
- **Area:** backend — `src/doctype/view_template_validator.cr`
- **Status:** FIXED (2026-12-11) — the auto `input` node binds a reference-item array in the validator, and the frontend dispatch renders it through the reference-list editor.

## Finding

A `core.DocumentView` form template cannot edit an `array` field whose `items` declare a `doctype` (a collection of references). Each node spelling refuses with a different 422:

- `input` refuses — the field is a container; the hint says "use an 'input-list' node".
- `input-list` refuses — the items are references; the message says "use an 'input' node".
- `input-reference` refuses — the bound type is a container.
- An `array` wrapper's child cannot re-bind the field (the scope shifts to the item properties).

The two affinity rules point at each other. The collection-reference form path is unauthorable through a DVT. The fallback form (no DVT) renders a working multi-select reference combobox, so the gap is DVT-authoring-only.

## Observed vs expected

- Observed (F10 fixture `lab.Widget.wrefs`): all four node spellings POSTed to `/Api/core/DocType/<id>/document_view` answer four different 422s that cycle the author between nodes. `/check` warns "add nodes that edit … f_refs" — unsatisfiable today.
- Expected: at least one node spelling binds a reference-item array; the fallback form's control proves the frontend can render it.

## Source confirmation

For a field `f_refs: {type: array, items: {doctype: …}}` — bound type `array`, item type `reference`:

- `src/doctype/view_template_validator.cr:122` — `CONTAINER_TYPES = Set{"array", "object", "dictionary", "data"}`. The array wrapper is a container.
- `src/doctype/view_template_validator.cr:517-519` — the binding check order: `input-list` gets its own rule; every other input hits the container check when `container_binding?(bound_type)` is true.
- `src/doctype/view_template_validator.cr:598-600` — `container_binding?("array")` is true → `input` and `input-reference` on the field answer `:error` (line 602-611). The container hint for `array` (line 674) says "use an 'input-list' node for string arrays, or an 'array' node with child inputs".
- `src/doctype/view_template_validator.cr:637-669` — `check_input_list_binding`: the array check passes, then the item type check runs. `LIST_ITEM_TYPES = Set{"string", "phone", "url", "color"}` (line 126). `reference` is not a member → `:error` at lines 660-664: "use an 'input' node — it renders the reference picker list for this field type".
- The rules cycle: `input` → "use input-list"; `input-list` → "use input". No node satisfies both.
- The comment at lines 654-659 promises: "The form editor for a reference list is the auto `input` node: it binds the field's collection shape and renders `ReferenceListEditor`". The code contradicts it — the container check at line 518 fires before any affinity check, so the auto `input` node cannot bind an array-typed field either. Either the container check must exempt reference-item arrays, or the comment is false.

## Fix direction (not implemented)

Let `input` (or a dedicated node) bind a reference-item array in the validator, consistent with the fallback form's combobox. Update the container check or the `input-list` rule — not both silently.

## Evidence

- `F10-render-sweep/evidence/branch-0.2.7-2026-12-10/step3-form-refs-deadend.txt` — four node spellings, four different 422s (QA workspace; not in this tree).
