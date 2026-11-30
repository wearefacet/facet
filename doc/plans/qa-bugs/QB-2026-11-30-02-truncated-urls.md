# QB-2026-11-30-02 — A long URL in the app settings is truncated and cannot be read

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H1H41X7CJQ5D31Y4RC41T91P`      |
| Title      | hovering URLs                                             |
| Status     | verified → **fixed** (readable chip in `2d53f84`; the domain-plus-path form landed next) |
| Filed      | 2026-11-26                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | frontend — app settings, `StringListEditor`               |
| Severity   | 🟡 usability (the user cannot check a redirect URL or a CORS origin) |
| Reporter   | QA                                                        |

## Problem

A Lovable app lost its connection to Facet. The user opened the app settings to
check the redirect URLs and the CORS origins by hand. The URLs show truncated,
so the user cannot check them. The user asks for a way to see the full URL: a
click, or a hover tooltip.

## Verified behaviour in the code

Redirect URIs and allowed origins are edited by
`frontend/src/lib/components/primitives/forms/StringListEditor.svelte`. Each
value is a chip:

- `.sle-chip` has `max-width: 32ch` (line 184).
- `.sle-chip-text` has `overflow: hidden; text-overflow: ellipsis;
  white-space: nowrap` (lines 187-193).
- The chip text has **no `title` attribute and no click handler**. There is no
  other surface (a details panel, a copy button) that shows the full value.

The truncation is confirmed. A URL longer than about 32 monospace characters
loses its tail, and the tail is the part that changes (`…/callback`,
`…:5173`). The user cannot verify the value.

The same component is used for `compatible_roles`, where truncation is
harmless. The defect is real for URL-shaped values.

## Way to fix

### USER INPU

Actually, we should change the form:
Now we have the domains + full path to the oauth/authorize

Instead, we should have:

List of domains, with protocol (e.g. https://example.tld:port, port optional)

Then a path e.g. /oauth/authorize (default when creating the app)

We authorize redirect for any domain + path

**Files:** `frontend/src/lib/components/primitives/forms/StringListEditor.svelte`,
`frontend/src/lib/components/primitives/forms/StringListEditor.stories.svelte`.

## Resolution

The form is redesigned. The Settings tab and the setup wizard now edit:

- **Redirect domains** — a chips list of domains (`scheme://host[:port]`), with
  the same scheme rule as before (https anywhere, http on localhost).
- **Redirect path** — one text input, default `/oauth/callback`.

The save composes one `redirect_uris` entry per domain at the shared path
(`composeRedirectUris`). The backend already matches any path for an entry that
carries none, so a domain alone authorizes every path; the composed entry pins
the callback path. No backend or migration change: `redirect_uris` keeps its
stored shape.

Files: `appValidation.ts` (+ spec), `AppSettingsForm.svelte`, `SetupForm.svelte`,
`ReviewPanel.svelte`, `StringListEditor.svelte` (monospace input), the message
files, and the three story files. The read-only `CredentialsPanel` still shows
the full stored URLs (domain + path) with a `title` and wrap — accurate and
unchanged.

## Note

Check the read-only app settings view too. If it renders the same values with a
different component, apply the same fix there.
