# QB-2026-11-30-03 — Publish leaves the user on the empty builder page

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H2Q040Q84EB88J0D2NFDHYW6`      |
| Title      | publication domain                                        |
| Status     | open → **verified** → **fixed** (2026-11-30)             |
| Filed      | 2026-11-30                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | frontend — builder draft store                            |
| Severity   | 🟡 usability (the user must navigate by hand after publish) |
| Reporter   | QA                                                        |

## Problem

When the user publishes a domain, the app stays on the "domain builder" page
with no draft selected (the draft was just published). The user asks to be sent
to the domain that was just published.

## Verified behaviour in the code

`publishDraft` in `frontend/src/lib/builderDraft.svelte.ts` (lines 327-371)
runs `publishDraftDomain`, then navigates with:

```ts
await goto(resolve('/Builder'));
await invalidateAll();
```

The code comment states the reason: "The draft URL is dead now. The live domain
view cannot render yet — its load resolves the name from the parent nav model,
which catches up only when the burst's invalidations re-run the layout load.
Land on the builder overview instead."

The result is the reported page: the builder landing with no active draft. The
`result` object from `publishDraftDomain` carries `result.domain`, so the target
name is available at this point. The fix is to navigate to the live domain
after the nav model catches up.

The behaviour is a deliberate choice with a known limitation, not a bug in the
publish call. The issue is a UX change: land on the new domain, not the builder.

## Way to fix

Navigate to the live domain after the publish burst settles.

1. `publishDraftDomain` returns `result.domain` (the live domain name). Read
   that name.
2. After `await waitForPublishBurst()`, run `await invalidateAll()` **first**, so
   the parent layout load rebuilds the nav model with the new domain.
3. Then `goto(resolve('/[domain=notApi]', { domain: result.domain }))`.

The comment warns that the nav model "catches up only when the burst's
invalidations re-run the layout load". So the order must be
`waitForPublishBurst` → `invalidateAll` → `goto`, not `goto` → `invalidateAll`
as today. Confirm this order in a browser: the domain dashboard must render,
not a 404 or an empty page.

Keep the builder landing as the fallback when the goto target does not resolve
(e.g. a grant ticket report is present — that path returns before the
navigation, see the `grant_tickets.length > 0` branch). The grant-ticket path
already returns `published` with a report and no navigation; keep it as is, or
send the user to the domain after the report dialog closes.

Add a story or a Vitest spec for `builderDraft.svelte.ts` that asserts the
`goto` target after a successful publish is the live domain route, not
`/Builder`.

**Files:** `frontend/src/lib/builderDraft.svelte.ts`,
`frontend/src/lib/builderDraft.spec.ts`.

## Related

`discardDraft` (`builderDraft.svelte.ts:273-297`) also goes to `/Builder`. That
is correct for a discard — there is no live domain to show. Do not change it.
