# F11-N1 — Template delete "Remove it from them" behaves as detach

- **Severity:** medium (yellow)
- **Class:** silent success
- **Area:** frontend — Configure access templates; backend — role update semantics
- **Status:** FIXED (2026-12-11) — no new flag: the remove resolution sends the write the role's remaining refs allow — a non-empty `template_refs` write (the compose row re-merges) or, when no ref remains, the empty-merge rights write (custom role, provenance kept). Detach keeps its payload and semantics.

## Finding

Deleting a role template with the "Remove it from them" resolution checked leaves each referencing role with the deleted template's rights kept, and writes detach provenance. The outcome is identical to "Detach them". The dialog promises "Each role drops this template and re-merges the rest". For a role whose only ref was the deleted template, re-merge-with-nothing should mean empty rights. The chosen resolution is discarded; the role keeps rights the admin chose to strip.

## Observed vs expected

- Observed: role `r` ends with `template_refs: []` but `permissions` still `[{"action":"read","on":"shop.Order"}]` and `derived_from` filled. Both resolutions produce this.
- Expected: "Remove it from them" → the role ends with the template's lines gone (empty merge when it was the only ref). "Detach them" → rights kept.

## Source confirmation

- `frontend/src/routes/Configure/access/templates/+page.svelte:320-347` — `resolveDelete(mode)`: the detach branch sends `{template_refs: []}`. The remove branch sends `{template_refs: currentRefs.filter((r) => r !== name)}`. When the deleted template is the role's only ref, the filter yields `[]`. Both modes send the same payload.
- `src/package/uninstall.cr:149-153` — the same `template_refs: []` write is the server's detach operation. The comment states the semantics: roles "detach first (keeps its materialized rights, records the provenance)". A `template_refs: []` write cannot say "re-merge with nothing".
- The API has no channel that expresses "remove the rights of this ref". The two dialog options collapse into one API call for single-ref roles.

## Triage notes

- The runtime evidence captured the radio state (`[checked]`), so this is not a UI selection bug. The payload shape is the defect.
- A multi-ref role is also affected: the remove branch strips only the deleted template's name from the refs, and the server treats the write as detach — the role keeps its materialized rights. The "re-merge the rest" promise never happens.

## Fix direction (not implemented)

Add an explicit resolution flag to the role write (or treat a remove-resolution `template_refs: []` write as an empty merge). The frontend must not reuse the detach payload shape for the remove resolution.

## Evidence

- `F11-role-templates/evidence/branch-0.2.7-2026-12-10/step6-delete.txt` (6.3 redo; radio state captured) — QA workspace; not in this tree.
- Repro: fresh stack; template `t` grants `read shop.Order`; role `r` with `template_refs: ["t"]` as its only ref; UI delete with "Remove it from them"; `GET /Api/iam/Roles/iam.Roles.r` shows detach semantics.
