---
title: Control what apps can reach
description: Set what an app may attempt with grants, and see how the grant and the role bound every request together.
type: how-to
audience: [admin]
features: [RBC-08, FE-12]
verified_at: eee55a2
sidebar:
  order: 0
---

Jo, a freelance developer, builds the Brightwater check-out app for the
warehouse. It lists today's bookings and marks items out and back in. Ravi
lets it read bookings and change items — and nothing else, no client names,
no prices. Two settings do that: a **grant** names what the app may attempt,
and the role it signs in with bounds what it may see and change. The two
bounds apply together on every request.

An external app gets access through a registration document. This page shows
how you set and change the bounds. The model behind them is on
[Apps, grants and roles](/build/apps/connect/what-an-app-can-do/).

## When to use this

- You register an app and must keep its reach narrow.
- An app needs more or less access than it has.
- You must switch an app off quickly.

## Before you start

- **The right.** You need `update` rights on `app.App` documents. The seeded
  `admin` and `editor` roles hold them.
- **The model.** Read [Apps, grants and roles](/build/apps/connect/what-an-app-can-do/)
  for the model behind this page.

## Steps

### 1. Create the app

Open **Configure → Apps** and start the wizard. Pick a preset. Public and
confidential apps sign in through the browser consent screen. A confidential
app can also use an API key. The setup step collects the name, the sign-in
origins, and the redirect addresses.

<!-- screenshot: configure-apps-wizard-permissions -->

### 2. Set the grants

The permissions step — or the Grants tab on an existing app — lists every
doctype by domain. Set one access level per doctype:

| Level | Grant actions |
| --- | --- |
| None | no entry |
| Read | `read` |
| Write | `read` + `write` — `write` covers create and update |
| Full | `read` + `write` + `delete` |

Named actions that the doctype declares appear as extra toggles once the
level is above None. A child doctype inherits its parent's level in the
editor; the save writes an explicit entry for it.

:::note[Targets are concrete]
A grant names one doctype, for example `crm.Contact`. Wildcard targets are
refused. An app that renders labels or definitions needs an explicit read
grant on `core.DocType`, or it hardcodes the values.
:::

The Brightwater check-out app carries these grants:

```json
{
  "grants": [
    {"target": "rentals.Booking", "actions": [{"name": "read", "required": true}]},
    {"target": "rentals.BookingLine", "actions": [{"name": "read", "required": true}]},
    {"target": "equipment.Item", "actions": [{"name": "read", "required": true}, {"name": "write", "required": true}]}
  ]
}
```

The app reads today's bookings and their lines, and reads and writes items.
It cannot reach companies, contacts, or any other doctype.

### 3. Pin the service role (confidential apps with API keys)

For a confidential app that uses an API key, the service account acts through
a machine identity. Pick its single role on the permissions step. The editor
warns when the role misses a required grant action, for example
`missing: update on fin.Invoice`. The warning does not block the save; the
real check runs on every request. The role must list
`api` in its connectivity channels, or key issuance refuses.

### 4. Publish and issue credentials

Publish sets the app status to `active`. Public and confidential apps receive
a client id and sign in through the browser consent screen. For a confidential
app, you can also issue an API key; the raw key shows once.

### 5. Change or revoke

Edit the grants on the Grants tab, or set the app to disabled. Facet re-reads
the app document on every request, so a change applies on the next request.
Nothing needs re-issuing.

## Explanation

### Two bounds, not one

The grant is the ceiling: it names the doctype paths and actions the app may
attempt. The role decides what exists to grant: Facet keeps only the actions
that the role also gives. Row scopes on the role still apply unchanged inside
the granted paths. A grant never widens a row filter.

### The grant pre-check

Every read, write, and action entry point runs the grant pre-check first. A
combination of domain, path, and action that no grant names is refused. An
app with an empty grant set is refused everywhere — this fails closed.

### The effective scope is re-resolved per request

The token never carries the grant. Facet reloads the app document and
re-resolves the intersection on every request. Tighten a grant, and the next
request runs under the tighter bound.

### What the app cannot reach

The effective scope lists concrete doctype paths only. A wildcard role line
collapses onto each granted doctype. A doctype that no grant names answers
the same denials that a role without read gives. For example, an app token
cannot read `core.DocType` unless a grant names it.

### Tokens, keys, and consent

- An app token (`typ: "app"`) rides the OAuth authorization code flow with
  PKCE and DPoP. Public and confidential apps both use this browser flow. The
  consent screen is always shown, and the signing account elects exactly one
  role for the app.
- Only a confidential app can hold an app-owned API key (the `app_api_key`
  channel). It authenticates the app's service account. Verification also
  checks the app: a key for a draft or disabled app answers the uniform `401`.
  The effective right is grant ∩ pinned role, computed per request.

### Attribution

Every app-channel mutation records the app id, and the audit list filters by
it. Login events carry the app id for app sessions. Denials at the pre-check
land in the login-event log — see [See who did what](/admin/history/audit/).

## The grant actions

`required: true` means the role must grant the action, or the role is unusable
for the app. `required: false` means Facet includes the action only when the
role grants it. Its absence never rejects the role.

## Troubleshooting

### Every route answers `401` with a valid key

The service role no longer covers every required action. The server log names
the missing actions, for example `update on fin.Invoice`. Widen the role or
lower the requirement.

### A call answers `403` for a doctype the app used to reach

The grant was narrowed or removed. The next request applies the change.

### The app cannot read labels or definitions

Grant `read` on `core.DocType`, or hardcode the values in the app.

### Sign-in fails after a role edit

A required grant action is missing on the elected role. Check the warning on
the app's Grants tab.

## Related

- [Apps, grants and roles](/build/apps/connect/what-an-app-can-do/) — the concept.
- [Roles and permissions](/admin/people/roles-and-permissions/) — the role side of the intersection.
- [API keys](/admin/apps-access/api-keys/) — the key channel.
- [See who did what](/admin/history/audit/) — app attribution in the log.
- Internals on GitHub: [app-system.md](https://github.com/wearefacet/facet/blob/master/doc/backend/app-system.md).
