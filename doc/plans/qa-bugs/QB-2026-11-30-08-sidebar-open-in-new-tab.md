# QB-2026-11-30-08-sidebar-open-in-new-tab.md

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H1E3DMZCRN5E601CYGP8VHVY`      |
| Title      | "ouvrir dans un nouvel onglet"                            |
| Status     | fixed (2026-11-30, Option A)                              |
| Filed      | 2026-11-26                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | frontend — sidebar domain selector (`NavPanel`)           |
| Severity   | 🟡 usability (cannot open a second domain in a new tab)   |
| Reporter   | QA                                                        |

## Problem

In the left sidebar domain list, the user cannot right-click and choose "open
in a new tab". The user wants to open a second domain in parallel without
leaving the current page.

## Verified behaviour in the code

The sidebar domain selector is `frontend/src/lib/components/primitives/surfaces/NavPanel.svelte`.
The domains render through a **Bits UI `Select`**, not anchor links:

- `<Select.Root type="single" value={activeDomainId} onValueChange={handleDomainSelect}>`
  (lines 201-202).
- `handleDomainSelect(id)` calls `goto(resolve('/[domain=notApi]', { domain: id }))`
  (lines 77-79).

A `Select` item is a `<div role="option">`, not an `<a href>`. The browser's
context menu offers no "open in new tab" for a non-link, and a middle-click
does nothing. The report is confirmed: the navigation is JavaScript-only, so
there is no native link affordance.

The other navigation links in the app are real anchors. For example
`DomainDashboard.svelte` uses `<a href={resolve(…)}>` (lines 380, 469, 503, 517).
The domain selector is the exception.

## Way to fix

**Option A — render the selector as a list of anchors.** (Chosen.) A native
`<details>` disclosure holds the domain rows as real
`<a href={resolve('/[domain=notApi]', { domain: id })}>` links. SvelteKit
handles a normal click (client-side navigation); the browser handles
Ctrl/Cmd-click and middle-click natively. The active domain keeps its
highlight (`aria-current="page"`).

## Applied fix (2026-11-30)

The `Select` domain picker in `NavPanel.svelte` is replaced by a `<details>`
disclosure (`data-testid="domain-switch"`):

- The `<summary>` keeps the current select-like look (dot, label, summary
  line, chevron) and its `aria-label`.
- Each domain row is an `<a class="domain-item" href={resolve(…)}>`, with
  `aria-current="page"` on the active domain.
- `handleDomainClick` writes `activeDomainId` only for an unmodified click,
  so a modified click (new tab) never changes the current tab's state.
- The collapsed rail opens the list as a floating panel beside the rail.
- A new `DomainLinks` story asserts each row is an `<a>` whose `href` is the
domain route.

`BuilderSidebar.svelte` does not use a domain selector — it shows the active
draft as a static tag plus a back-link — so it needs no change.

**Files:** `frontend/src/lib/components/primitives/surfaces/NavPanel.svelte`,
`frontend/src/lib/components/primitives/surfaces/NavPanel.stories.svelte`.

## Related

The builder sidebar (`BuilderSidebar.svelte`) does not render this selector
(see Applied fix), so no further change is needed.
