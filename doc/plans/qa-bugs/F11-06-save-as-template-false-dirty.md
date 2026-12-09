# F11-06 — Save-as-template + "make role follow it" leaves a false dirty state

- **Severity:** low
- **Class:** UX false-dirty state (re-observation)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/routes/Configure/access/roles/+page.svelte:270-301`, `frontend/src/lib/components/features/admin/RbacEditor.svelte:182-183`, `frontend/src/lib/components/features/admin/RbacEditor.svelte:221`, `frontend/src/lib/components/features/admin/RbacEditor.svelte:254-262`, `frontend/src/lib/components/features/admin/RbacEditor.svelte:276-296`, `frontend/src/lib/components/features/admin/RbacEditor.svelte:531-536`, `frontend/src/lib/unsavedEdits.ts:41-59`

## Reported problem

Re-observation (original in external QA repo `findings/INDEX.md`, 2026-12-07 F11 run). One-liner: "save-as-template + 'make role follow it' leaves a false dirty state — beforeunload fires on navigate with zero keystrokes — original stands." After the save-as-template flow completes with the follow option checked, the roles editor behaves as if it holds unsaved edits, although the editor itself received no input.

## Verification

The flow and the false dirty flag trace cleanly through the source:

1. The host handler `saveAsTemplate` (`frontend/src/routes/Configure/access/roles/+page.svelte:270-301`) creates the `iam.RoleTemplate` document, and when `follow` is set it PATCHes the role with `template_refs: [payload.name]` (`:282-293`), then refreshes the page data with `loadAll()` + `invalidateAll()` (`:294-295`). It never touches `selectedRoleId`.
2. In `RbacEditor`, the refreshed roles prop updates `loadedRole` (`RbacEditor.svelte:175-180`), so `serverRefs` becomes `['<new template>']` (`:182`) and `serverComposed` turns true (`:183`).
3. The only re-baseline path for the composition state is the role-switch effect, which runs when `committedRoleId !== selectedRoleId` (`RbacEditor.svelte:276-296`). The selected role did not change, so the effect does not re-run. `workingRefs` stays `[]`.
4. `composed` derives true (`(serverComposed && !localCustom) || pendingCompose`, `RbacEditor.svelte:221`), and `dirty` in composed mode is `refsDirty` (`:262`), which is `JSON.stringify([]) !== JSON.stringify(['<new template>'])` (`:255`) — true. The editor holds zero user input: the name/label keystrokes live in the dialog's own state (`NewTemplateDialog.svelte:49-55`), not in the editor.
5. The editor registers the gate `unsavedGate = () => dirty` (`RbacEditor.svelte:531-536`). The shared handler arms `beforeunload` whenever a gate is registered (`unsavedEdits.ts:41-51`) and calls `preventDefault` when the gate answers true (`unsavedEdits.ts:53-59`) — the browser leave dialog fires on tab close and reload. The Save and Discard buttons also arm (`disabled={!dirty || saving}`, `RbacEditor.svelte:691`, `:696`).

Two precision notes on the report's wording:

- "on navigate": on this page the armed gate affects tab close and reload (the shared `beforeunload` handler). In-app link navigation out of the roles list is not intercepted — the gate's navigation-guard consumers live elsewhere (the role-detail layout's tab switch, `frontend/src/routes/Configure/access/roles/[id]/+layout.svelte:39-47`, and the document form's guard, `DocumentForm.svelte:457-462`). No `beforeNavigate` guard exists for the roles list page.
- The false dirty state is not only cosmetic. In this state a Save click sends `{ template_refs: workingRefs }` with `workingRefs = []` (`RbacEditor.svelte:490-491`), and the host PATCHes that verbatim (`roles/+page.svelte:190-205`). Per the field contract, "Empty means the role is custom" (`data/seeds/iam.Roles/definition.yml:82-88`), so the save silently detaches the role from the template the flow just created. What happens to the role's stored `permissions` on that write could not be settled from source (the seed Lua script carries no `template_refs` logic; the derivation rules were not traced further) — but the detach itself follows from the definition text.

One extra click already clears the flag: Discard in composed mode resets `workingRefs = [...serverRefs]` (`RbacEditor.svelte:506-527`).

## Veracity

The reported behaviour holds in full: after save-as-template with follow, the editor's dirty flag is true with zero editor keystrokes, and the armed `beforeunload` fires the browser leave dialog on close/reload. The mechanism is exactly a stale baseline: the host's follow write changes `serverRefs` under a role whose id never changes, and the re-baseline effect keys on the role id only. The report's "on navigate" wording is slightly loose (close/reload, not in-app link navigation), and it understates the impact: the armed Save button would send `template_refs: []` and detach the fresh follow. Verdict: CONFIRMED.

## How to repeat

1. 🖎 Open `/Configure/access/roles` and select a custom role (no templates, `template_refs` empty).
2. 🖎 Click "Save as template". The NewTemplateDialog opens.
3. 🖎 Fill name and label, tick "make this role follow it", confirm. The dialog closes on success; the host creates the template and PATCHes the role (`roles/+page.svelte:275-295`).
4. 🖎 Zero keystrokes went into the editor. The badge flips to Composed, but Save and Discard are enabled and the dirty flag is true (`RbacEditor.svelte:255-262`).
5. 🖎 Press F5 (or close the tab): the browser leave dialog fires (`unsavedEdits.ts:53-59`). The role detail layout's tab-switch guard would confirm the same false state on the detail routes.

## Fix options

1. **Re-baseline after a successful follow flow.** In the editor's dialog wrapper (`RbacEditor.svelte:909-920`), when `handleSaveTemplate` resolves `null` and `follow` is true, call `resyncCommitted()` (`RbacEditor.svelte:305-320`). The host awaits `loadAll()` before returning, so the refreshed `serverRefs` are visible when the call reads them — the same pattern `save()` already uses (`RbacEditor.svelte:498`). Gate the call on `follow === true`: with `follow` false the role document did not change, and a re-baseline would discard the user's real in-progress edits. Trade-off: none for the follow path — the role's server state changed, and the local working copy must follow it; a queued rebuild (`pendingCompose`) is lost server-side on the follow write anyway, so the reset matches server truth.
2. **Widen the role-switch effect to re-baseline when `serverRefs` changes.** The effect's own comment rules this out: an unrelated refresh of the same role must not discard in-progress edits (`RbacEditor.svelte:270-273`) — a queued compose or a session detach would silently drop. Higher regression risk than option 1.
3. **Host forces a selection reset after the follow write.** Clearing and re-setting `selectedRoleId` would re-run the switch effect, but it remounts editor state and flickers, and it is an indirect way to spell "re-baseline". A hack; not in line with the project's keep-code-clean rule.
4. **Do nothing.** The user can click Discard once. Trade-off: the false state arms a Save click that PATCHes `template_refs: []` and silently detaches the role from the template it just started following — a data-affecting trap, not a cosmetic one.

**Recommendation:** Option 1 — it reuses the existing `resyncCommitted()` primitive at the one point where the server state legitimately moved under the editor, and it removes both the false leave dialog and the accidental-detach Save hazard.
