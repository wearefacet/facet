# F11-05 — A PATCH that carries derived_from wipes the stored provenance

- **Severity:** high
- **Class:** silent-success (DATA LOSS)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `src/rbac/role_composition.cr:33-92`, `src/rbac/role_composition.cr:148-175`, `src/document/update.cr:176-204`, `src/document/update.cr:354-390`, `src/document/update.cr:396-458`, `src/document/update.cr:1099-1140`, `src/document/create.cr:422-426`, `spec/rbac/role_composition_spec.cr:28-149`

## Reported problem

Re-observation (original in the external QA repo, `findings/INDEX.md`, 2026-12-07 F11 run): "PATCH carrying `derived_from` → 200 and **wipes** the stored provenance (`derived_from: null` after) — original stands; `strip_client_derived_from` deletes the key from the merged doc instead of restoring the stored value."

## Verification

- The merge runs first. `Document::Update` deep-merges the patch over the stored content with RFC 7386 semantics — a null patch value removes the key, any other value replaces it (`src/document/update.cr:176-191`, `1099-1140`). After the merge, the stored `derived_from` is already gone from the working copy: replaced when the patch carries a value, removed when it carries null.
- The gate runs on the merged copy. For `iam.Roles` the update pipeline calls `RBAC::RoleComposition.normalize(db, "update", current, merged, patch, auth_context)` and keeps the returned content as the content to persist (`src/document/update.cr:368-372`).
- The strip deletes instead of restoring. With the patch not naming templates and not triggering the detach branch, `normalize` reaches `strip_client_derived_from` (`src/rbac/role_composition.cr:56-67`). The method triggers when the patch carries the key at all, then deletes `derived_from` from the merged hash: `result = merged_h.dup; result.delete("derived_from")` (`src/rbac/role_composition.cr:81-92`). It never reads the stored value, although `normalize` holds it as the `previous` argument (`src/rbac/role_composition.cr:36`). The comment states the intent — "`derived_from` is server-written only — a client value is ignored" (`src/rbac/role_composition.cr:65-66`) — but ignoring the client value would mean keeping the stored one.
- The wipe persists. `finalize_and_persist` diffs the gated merged content against the stored content and lands the diff (`src/document/update.cr:440-446`); `derived_from` shows as removed. The answer is 200 — the write itself is valid. The stored provenance object (`refs`, `revisions`, `detached_at`, `detached_by`, written by the detach path, `src/rbac/role_composition.cr:148-161`) is gone from the projection.
- Reachability. The strip runs when the patch carries `derived_from` and the patch neither names templates (the compose branch returns earlier, `src/rbac/role_composition.cr:50-54`) nor triggers detach (`src/rbac/role_composition.cr:56-63` — needs previous `template_refs` plus a rights write or an explicit empty refs array). A custom role — exactly the role that holds `derived_from`, because detach emptied its `template_refs` — therefore loses its provenance on any PATCH that echoes the full document back. The minimal case is a one-field PATCH: `{"derived_from": null}`.
- The frontend does not feed the defect. The roles editor sends partial payloads — `template_refs` for a composed save, `permissions` + `visible_tags` for a custom save — and never echoes `derived_from` (`frontend/src/lib/components/features/admin/RbacEditor.svelte:52-64,479-500`). Raw API clients that round-trip whole documents do.
- No spec covers it. `spec/rbac/role_composition_spec.cr:28-149` covers compose, ambiguous writes, unknown templates, detach, propagation, the delete guard, and impact — no case sends a client-supplied `derived_from` on update.
- The create path is correct. Create passes the body as both merged and patch (`src/document/create.cr:422-426`); the strip then removes a client value from the payload itself, and nothing stored is lost.

## Veracity

The report holds, including its root-cause guess: the strip deletes the key from the merged document instead of restoring the stored value, so a PATCH that merely mentions `derived_from` — even with its current value echoed back, even as null — removes the server-written provenance and answers 200. Verdict: CONFIRMED. Impact notes: the UI flows are safe; API read-modify-write clients are not. A fix changes PATCH outcomes (a value that used to vanish now survives) — acceptable, but it belongs in the release notes. No migration is needed, and no stored data is at risk from the fix itself; provenance already wiped is recoverable only from the mutation history within the retention window.

## How to repeat

1. ⇄ `POST /Api/iam/RoleTemplate` with `{"name":"sales_rep","permissions":[{"action":"read","on":"core.Domain"}]}`.
2. ⇄ `POST /Api/iam/Roles` with `{"name":"sales","level":20,"template_refs":["sales_rep"]}` → composed role.
3. ⇄ `PATCH /Api/iam/Roles/iam.Roles.sales` with `{"permissions":[{"action":"read","on":"core.Domain"}]}` → 200; a GET now shows `derived_from` with `refs`, `revisions`, `detached_at`, `detached_by`.
4. ⇄ `PATCH /Api/iam/Roles/iam.Roles.sales` with `{"derived_from":null}` (or the whole content echoed back) → 200.
5. ⇄ `GET` the role → the `derived_from` key is absent. The provenance is gone; no error surfaced.

## Fix options

1. Restore the stored value in the strip. `strip_client_derived_from` gains the `previous` content (normalize already holds it) and copies `previous["derived_from"]` back into the merged content instead of deleting. Create passes `previous = nil`, so create keeps its current behaviour: the client value is dropped from the payload. Trade-off: smallest diff at the exact fault point; the "client value is ignored" comment becomes true; a mention-only PATCH can turn into an empty diff, which the existing no-op fast path handles.
2. Strip from the incoming patch before the merge. Equivalent outcome — the stored value never leaves the merge base — but the filter must hook the generic update pipeline for one doctype. Trade-off: touches the shared merge step for a role-only rule.
3. Refuse a client-supplied `derived_from` with 422. Loud, but it breaks read-modify-write clients that echo the whole document — a pattern the merge semantics otherwise support — for a field the client cannot write anyway. The frontend does not echo it, so UI flows stay safe; API integrations would start failing.

Any option needs the missing spec case: a PATCH carrying `derived_from` on a detached role keeps the stored object.

**Recommendation:** Option 1 plus the missing spec — the most surgical fix at the fault point, with no new error surface.
