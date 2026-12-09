# F11-03 — "Copy of an existing role" start is unreachable in the app

- **Severity:** high
- **Class:** dead feature (re-observation)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/lib/components/features/admin/NewRoleDialog.svelte:39-49, frontend/src/lib/components/features/admin/NewRoleDialog.svelte:336-358, frontend/src/routes/Configure/access/roles/+page.svelte:341-354`

## Reported problem

Re-observation (original in the external QA repo `findings/INDEX.md`, 2026-12-07 F11 run): "the 'Copy of' start in the new-role dialog is unreachable — original stands; `c3411669` only added an `aria-label` to the dead copy `<select>` (the `roles` prop is still not passed by `roles/+page.svelte`)."

## Verification

The copy start is gated on the `roles` prop. `{#if roles.length > 0}` wraps both the "Copy of an existing role" radio choice (`frontend/src/lib/components/features/admin/NewRoleDialog.svelte:337-343`) and its select (`:344-357`). The prop defaults to `[]` (`:42`) and is documented as "Existing roles for the copy start" (`:48-49`).

The only application call site passes `templates` but not `roles` (`frontend/src/routes/Configure/access/roles/+page.svelte:343-354`). So `roles.length` is 0 in the app, and the whole copy block never renders. The start label is "Copy of an existing role" (`frontend/messages/en.json:2504`).

Commit `c3411669` (2026-12-07, "fix(configure): give the new-role copy select an accessible name") changed only `NewRoleDialog.svelte` and added `aria-label={m.rbac_start_copy()}` to the select. It did not touch the call site. The select it names renders only when `roles` is non-empty — which never happens in the app.

Everything behind the gate works. The dialog defines the `copy` start mode and validates it (`NewRoleDialog.svelte:34-37`, `:121-127`). The page implements the copy create: it loads the source role and clones its rights (`roles/+page.svelte:229-238`). Only the Storybook stories pass `roles` (`frontend/src/lib/components/features/admin/NewRoleDialog.stories.svelte:253-260`, `:299-306`), so only stories exercise the flow.

The data is already at hand: the page's `loadAll` fetches the roles list (`roles/+page.svelte:100`) into the `roles` state (`:55`). A caller who can open the dialog has already loaded that list in the same `Promise.all` that gates the page.

## Veracity

CONFIRMED. The report's claims all hold: the prop is not passed, the copy select never renders in the app, and `c3411669` added only an accessible name. One precision: with the prop absent, the whole "Copy of an existing role" choice is hidden, not shown empty — the feature is invisible, not visibly damaged.

## How to repeat

1. 🖎 Open `/Configure/access/roles` and choose "New role".
2. 🖎 Complete step 1. Step 2 shows "Follow role templates" (when templates exist) and "Start empty". "Copy of an existing role" does not appear.
3. ⇄ Code check: the block is gated on `roles.length` (`NewRoleDialog.svelte:336`); the call site passes no `roles` prop (`roles/+page.svelte:343-354`).

## Fix options

1. **Pass the roles prop.** Map the page's loaded `roles` state to `{name, label}` rows and pass them to the dialog. The list is already in page state (`roles/+page.svelte:55`). Trade-off: none of substance; the same load that renders the dialog already fetched the list, and a caller who cannot list roles cannot reach this dialog at all (`:98-104`). The F04-N1 degrade does not touch this list.
2. **Remove the copy affordance.** Drop the `roles` prop, the copy block (`:336-358`), the `copy` start mode, and the page's copy branch. Trade-off: deletes a designed, fully implemented flow; a larger diff across dialog, page, and stories.
3. **Keep as is and document.** The copy start exists only in stories. Trade-off: unreachable feature code ships in the app; the finding recurs.

**Recommendation:** Option 1 — the data is already in page state and the flow behind the prop is complete; one prop line makes a designed feature reachable.
