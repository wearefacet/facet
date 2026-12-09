# F11-01 — Templates page has no sidebar entry

- **Severity:** low
- **Class:** navigation gap (re-observation)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/routes/Configure/+layout.svelte:97-109, frontend/src/routes/Configure/+layout.svelte:147-193, frontend/src/routes/Configure/access/roles/+page.svelte:309-315`

## Reported problem

Re-observation (original in the external QA repo `findings/INDEX.md`, 2026-12-07 F11 run): "`/Configure/access/templates` has no sidebar nav entry — original stands."

## Verification

The route exists: `frontend/src/routes/Configure/access/templates/+page.svelte`, added by commit `c83186d2` ("feat(configure): role templates in the access admin").

The Configure sidebar has no entry for it:

- The `access` group lists exactly Roles, Assignments, Accounts (`frontend/src/routes/Configure/+layout.svelte:171-187`).
- The `ConfigureNavRoute` type, which types every sidebar and palette route, names no templates route (`:97-109`).
- The command palette's `access` block lists Roles, Assignments, Accounts too (`:323-344`).

The only in-app path to the page is the "Templates" button in the roles page header (`frontend/src/routes/Configure/access/roles/+page.svelte:311-313`; `frontend/messages/en.json:2384`), plus a typed URL. `doc/frontend/access-roles.md` documents the templates page (section "Template editor and templates page", `:89`).

Whether the omission was deliberate: could not settle from source. The commit that added the page added no nav entry, and no comment in the layout or the page marks the omission as intentional.

## Veracity

CONFIRMED. The re-observation matches the source: no sidebar entry, no palette entry, no `ConfigureNavRoute` member. The page is reachable only from the roles header link or a direct URL.

## How to repeat

1. 🖎 Open `/Configure`. The ACCESS sidebar group shows Roles, Assignments, Accounts — no Templates.
2. 🖎 Open the command palette and type "templates". No access-templates command appears.
3. 🖎 Open `/Configure/access/roles`. The header carries the "Templates" button — the only in-app link.

## Fix options

1. **Add a gated nav entry (and its palette twin).** Put a Templates row in the `access` group, shown only when `can('iam.RoleTemplate', 'read')` holds. The layout already gates a single item this way (platform settings, `frontend/src/routes/Configure/+layout.svelte:353-361`); the palette can push the entry under the same condition. Trade-off: the Access group grows to four rows; the section guard stays on `update iam.Roles` (`frontend/src/lib/configure/sections.ts:78`), so the row gate and the page's own 403 handling must stay consistent (see F04-N1).
2. **Keep the current shape and document the path.** The roles page link stays the single path; `doc/frontend/access-roles.md` already covers the page. Trade-off: no code change; the finding will recur in every navigation audit.
3. **Own sidebar group.** Give templates its own group. Trade-off: too much weight for one page.

**Recommendation:** Option 1, after a quick check with the team that the omission was not deliberate — the per-item gate pattern already exists, and the page is a full CRUD surface, not a sub-view.
