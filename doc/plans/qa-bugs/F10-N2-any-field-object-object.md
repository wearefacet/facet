# F10-N2 — `any` field with a non-scalar value shows `[object Object]` in forms

- **Severity:** low (white)
- **Class:** misleading display; typing over it commits a string
- **Area:** frontend — DVT form controls (`DvtInputText`, `autoInput.ts`)
- **Status:** FIXED (2026-12-11) — both form surfaces (DVT `input` text control and the fallback form) show non-scalar `any` values as JSON text, parse the text back on commit, and keep the last valid value with a field error on invalid JSON.

## Finding

The auto `input` node (and the fallback form) renders an `any` field whose value is an object or array as the literal text `[object Object]`. Untouched saves preserve the value (verified byte-identical), but the display misleads, and typing over it commits a string. Read surfaces render JSON text correctly.

## Observed vs expected

- Observed: F10 fixture `lab.Specimen` with `f_any = {"free":[1,2]}` → the DVT form edit shows the Any textbox with `[object Object]`.
- Expected: the control shows the JSON text, like the read pipeline (`FieldValue`).

## Source confirmation

- `frontend/src/lib/doctype/autoInput.ts:154-169` — the default dispatch branch handles `any`: the comment reads "Scalars, `any`, and the no-definition fallback: a text input". `any` never matches a specialized branch, so it dispatches to `input-text`.
- `frontend/src/lib/components/features/document-view/DvtInputText.svelte:59-61` — the form seeds the values bag with the raw value (`values[template.field] = content[template.field] ?? ''`). An object or array rides as-is.
- `frontend/src/lib/components/primitives/forms/Input.svelte:112-129` — the value binds onto a native `<input>` element. The DOM stringifies a non-scalar to `[object Object]`.
- The untouched-save claim agrees with the code: the bag keeps the original object until the user types; `oninput`/`onchange` write the input's string into the bag (lines 142-152), so only a typed-over field commits a string.
- The read path renders JSON text correctly through `DvtValue` (line 158) — the two pipelines disagree.

## Fix direction (not implemented)

Serialize non-scalar `any` values to JSON text in the form control, and parse the text back on commit — the same shape the read pipeline shows.

## Evidence

- Repro in the finding: open the DVT form edit for `lab.Specimen`; the Any textbox shows `[object Object]`; save untouched → value preserved byte-identical; read surfaces show the JSON text.
