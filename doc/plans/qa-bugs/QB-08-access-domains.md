# QB-08 — access domains (enter a domain from the Domains page)

- **Issue:** `06H2Q9VWZM09NEFH7Z248B79T6`
- **Status:** FIXED
- **Severity:** low (UX)
- **Verified against:** HEAD `a5bf798`, branch `0.2.5`

## Reported problem

On the Domains page (`/Configure/domains`) the user cannot enter a domain. They can create a draft
copy or open its configuration, but not enter the domain itself. The user wants a click on the
domain **name** to enter it. (They can enter from the dashboard or the top of the sidebar.)

## Verification

`frontend/src/routes/Configure/domains/+page.svelte` renders `DomainsList` and passes only two
callbacks: `onopenbuilder` and `onconfigure`.

In `frontend/src/lib/components/features/configure/DomainsList.svelte`, each published row renders:

```
<p class="row-name row-name-lg">{d.label}</p>   <!-- plain text -->
…
<Button variant="secondary" size="sm" onclick={() => onconfigure(d.id)}>Configure</Button>
```

The name is a plain `<p>`, not a link. The only action is "Configure", which calls `onconfigure`
→ `goto('/Configure/domains/[slug]')`. Nothing navigates to the live domain
(`/[/[domain=notApi]]({ domain: d.id })`).

## Assessment

Confirmed. There is no path from the Domains page name to the live domain listing. The report is
accurate.

## Next action

- Make the published row's name a link to the live domain:
  `<a href={resolve('/[domain=notApi]', { domain: d.id })}>` styled like `row-name-lg`. A real anchor
  also restores native middle-click / open-in-new-tab (the same rule as QB-03).
- Keep the "Configure" button as is.
- Add a play assertion in `DomainsList.stories.svelte` that the row name is an anchor to the live
  domain.
- No backend change.

## Fix (2026-11-30)

- `DomainsList.svelte`: the published row name is now `<a class="row-name row-name-lg" href={resolve('/[domain=notApi]', { domain: d.id })}>`. A plain click navigates client-side; a modified or middle click opens a new tab. The "Configure" button is unchanged.
- `DomainsList.stories.svelte`: the `DraftsAndPublished` play asserts each published row name is a `link` to `/crm` and `/billing`.
- Validation: `pnpm check` clean (0 errors, 0 warnings); the `DomainsList` story suite passes (2/2); Prettier clean.
