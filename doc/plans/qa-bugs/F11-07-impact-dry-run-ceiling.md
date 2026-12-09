# F11-07 — template impact dry-run skips the role ceiling

- **Severity:** low
- **Class:** permission gap (read-only preview)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `src/iam/routes.cr:859-887`, `src/rbac/role_template_impact.cr:11-45`, `src/rbac/role_authority.cr:172-222`

## Reported problem

(Re-observation; the original write-up lives in the external QA repo `findings/INDEX.md`, 2026-12-07 F11 run.) The impact dry-run is grant-gated but not ceiling-gated: a level-40 caller gets the level-60 role's diff for a template her save cannot touch.

## Verification

The impact route is grant-gated only. `POST /Api/iam/RoleTemplate/:name/impact` runs `authorize(env, "update", "iam.RoleTemplate")` and nothing else (`src/iam/routes.cr:870-884`). It then calls `RBAC::RoleTemplateImpact.call` on a read-only database handle (`src/iam/routes.cr:882-884`).

The service applies no ceiling check. `RoleTemplateImpact.call` lists every composed role that references the template (`RoleComposition.referencing_roles`, `src/rbac/role_template_impact.cr:33`), merges current against proposed content, and returns per role: the full permission lines added and removed (`p.to_h`, `src/rbac/role_template_impact.cr:83-91`), the visible-tag deltas, the live member count (`src/rbac/role_template_impact.cr:115-122`), and the `widens` flag. No level comparison exists in the module.

The save side is ceiling-gated. `Document::Update` runs `RBAC::RoleAuthority.authorize_transition(db, "update", …)` inside its write gates (`src/document/update.cr:380-384`). For `iam.RoleTemplate` that is `authorize_role_template` (`src/rbac/role_authority.cr:172-188`): "the template's ceiling is the highest level among the composed roles that reference it"; when the ceiling exceeds the caller level, the write is denied with "template is referenced by a role at level N, above the caller level (M)" (`src/rbac/role_authority.cr:182-188`; `template_ceiling` at `src/rbac/role_authority.cr:204-222`). A propagated re-merge write to a role above the caller is denied the same way (`src/rbac/role_authority.cr:240-244`), and a denial aborts the whole transaction (`src/document/role_template_propagation.cr:20-27`, `39-53`).

So the reported gap is real: a level-40 caller holding `update iam.RoleTemplate` receives the full diff for a template referenced by a level-60 role, while her save of that template answers `403`.

The frontend caller is the template editor's pre-save flow. `TemplateImpactDialog` is "the pre-save preview for a used template"; confirming lets the host issue the template write (`frontend/src/lib/components/features/admin/TemplateImpactDialog.svelte:5-20`). `fetchTemplateImpact` POSTs the impact endpoint (`frontend/src/lib/iam/roleTemplateApi.ts:47-67`). The editor defers its write to this flow (`frontend/src/lib/components/features/admin/TemplateEditor.svelte:64-67`, `188-198`). The UI does not pre-check the composed roles' levels, so a below-ceiling editor sees the diff, and the save then fails at confirm.

What the preview discloses: the full permission lines of the composed roles (action, domain, path, scope, except), the tag deltas, and the member counts — content the caller may be unable to read directly on `iam.Roles`. The route is read-only: it opens a read-only handle (`src/iam/routes.cr:882`), and the service writes nothing.

## Veracity

The claim holds exactly as re-observed. Two boundaries keep the exposure narrow: the caller must hold `update iam.RoleTemplate`, so the audience is template editors; and the answer is a merge of current and proposed content, so it also reveals the current lines of the composed roles (the `lines_removed` side and the merge baseline). The route's stated purpose is pre-save preview ("The editor calls this before saving a used template", `src/rbac/role_template_impact.cr:15-18`), which makes the ceiling divergence a workflow defect as much as a disclosure one: the preview ends in a save the ceiling refuses.

## How to repeat

1. ⇄ As a level-40 role holding `update iam.RoleTemplate`, `POST /Api/iam/RoleTemplate/<name>/impact` with a proposed content body → `200` with, for every composed role including the level-60 one: `lines_added`, `lines_removed`, `tags_added`, `tags_removed`, `members`, `widens`.
2. ⇄ With the same caller, save the template (`PATCH /Api/iam/RoleTemplate/iam.RoleTemplate.<name>`; the doc id is the named form, `src/document/create.cr:721-725`) → `403` "template is referenced by a role at level 60, above the caller level (40)".

## Fix options

1. **Ceiling-gate the dry-run like the save.** After the name is resolved, compute the template ceiling and answer `403` naming the ceiling when it exceeds the caller level. `RoleAuthority.template_ceiling` is private today (`src/rbac/role_authority.cr:204`), so either expose a small public helper or run the check inside `RoleTemplateImpact.call` with the caller level passed in. Trade-offs: additive, read-only path, no data change; aligns preview with save; the frontend already surfaces endpoint errors (`frontend/src/lib/iam/roleTemplateApi.ts:66`); it also removes a workflow that today ends in a refused save. If a preview-without-save workflow is wanted, this option removes it.
2. **Keep the preview, degrade the payload for above-ceiling templates.** Return role names and member counts only, with no permission lines or tags. Trade-offs: more code than option 1; still discloses role names and member counts; the caller still cannot act on the result.
3. **Document the gap as accepted.** State in the RBAC docs that the impact preview is grant-gated (`update iam.RoleTemplate`), read-only, and not ceiling-gated, while the save is. Trade-offs: zero code risk; the disclosure of above-level permission contents stays.

**Recommendation:** Option 1 — the endpoint's documented purpose is to precede the save, so the same ceiling on both steps removes both the disclosure and the workflow that ends in a refused save, with one small check.
