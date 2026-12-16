---
title: Read the app's schema
description: Fetch one app's data cross-section — permissions, grants, and doctype schemas — from the discovery endpoint.
type: how-to
audience: [developer]
features: [APP-13]
verified_at: 4e452a2
sidebar:
  order: 6
---

Your app or coding agent needs to know what it may call: which doctypes,
which fields, which actions. Ask the instance instead of guessing. One
call to the discovery endpoint returns the app's whole data
cross-section: the permissions the credential holds, the app's declared
grants, and the schema of every doctype the credential can reach.

> **For agents:** Fetch `GET /Api/iam/apps/<slug>/discovery` with the app
> credential (a DPoP app token or an app-owned API key
> `Authorization: Bearer fct_…`). The answer carries `app`, `role`,
> `permissions`, `scopes`, `grants`, and `doctypes` — field names, types,
> and actions, cut to what the credential reaches. The response carries a
> strong `ETag`; send it back as `If-None-Match` and a `304` means
> nothing changed. A refused caller gets `404` — the body names nothing.

## When to use this

Call the discovery endpoint when:

- You build an app against a Facet instance and need the real field
  names, types, and actions — not invented ones.
- You write a coding-agent prompt and want the schema in the agent's
  context before it writes code.
- Your app starts up and needs to adapt to a schema that may have moved
  since the last boot.

For domain modelling, not app code, see
[Build domains with a coding agent](/build/model/in-files/with-a-coding-agent/).

## Before you start

- A running Facet instance, and an app registered on it (the slug). The
  running example uses the slug `brw-checkout`.
- A credential. Two kinds work, and they answer with the same shape:
  - **App credential** — an app token (`Authorization: DPoP <token>`) or
    an app-owned API key (`Authorization: Bearer fct_…`). The endpoint
    serves the app's own pinned role. The slug must name the credential's
    own app.
  - **User credential** — a browser session cookie or a user API key.
    The endpoint serves the caller's active role, or the role named by
    `?role=<id>` when the account holds it. This is the build-time
    channel: a developer asks "what would this role see through the
    app?".
- The two answers match: for the same role, the build-time answer and
  the run-time answer are byte-identical.

## Steps

### 1. Call the endpoint

```sh
curl -sk -H "Authorization: Bearer fct_…" \
  https://facet.localhost:3443/Api/iam/apps/brw-checkout/discovery \
  | jq '{role, permissions, doctypes: (.doctypes | keys)}'
```

The answer names the pinned role, the actions the credential holds per
doctype, and the doctypes the credential reaches:

```json
{
  "role": "iam.Roles.checkout",
  "permissions": {
    "sales.Order": ["read", "create", "update"]
  },
  "doctypes": ["sales.Order"]
}
```

### 2. Read the payload

| Key | Content |
| --- | --- |
| `app` | `id`, `slug`, `display_name`, `description` — no `client_id`, no redirect URIs, no secrets |
| `role` | The role the answer was resolved against |
| `permissions` | Action names per doctype id, for example `"sales.Order": ["read", "update"]` |
| `scopes` | The scope aliases per doctype and action, for example `{"sales.Order": {"read": ["mine"]}}` |
| `grants` | The app's declared grants, each action with its `required` flag and whether it is `active` for this role |
| `doctypes` | One schema per doctype the scope reaches, including the composition children of a reached doctype: `fields`, `actions`, `children`, `member_of`, `sidecars`, `scopes` |

The `doctypes` schemas carry the real field names and types, with the
fields the role cannot see removed and the named actions cut to the
granted ones. A doctype the scope does not reach does not appear — the
answer is a cross-section, not the installation. A grant on a parent
doctype brings the schemas of its composition children too — each one
only when the role carries a line for the action at every level of that
child's path, the same chain rule the API applies to the rows.

### 3. Revalidate instead of re-downloading

The response carries a strong `ETag` and answers
`Cache-Control: private, no-cache`. Send the `ETag` back on every later
call:

```sh
curl -sk -H "Authorization: Bearer fct_…" \
  -H "If-None-Match: \"<etag>\"" \
  https://facet.localhost:3443/Api/iam/apps/brw-checkout/discovery
```

`200` returns the fresh payload; `304` means nothing changed. An app
that calls discovery on every boot pays one conditional GET.

### Use the SDK or the CLI

The TypeScript SDK wraps the endpoint and keeps its own ETag store, so a
client that calls `discovery()` on every boot revalidates by itself:

```ts
const discovery = await facet.discovery('brw-checkout');
```

A refused call raises `NotFoundError`.

The developer CLI writes the payload to a file and revalidates it on
every later run — the file stays untouched while the answer is
`unchanged`:

:::note
Run the command in the app's project folder, after
`pnpx @facetapp/cli init` wrote `facet.config.json` — the command reads the
instance address and the app slug from that file.
:::

```sh
pnpx @facetapp/cli discover --out facet.schema.json
```

## Status codes

| Status | When |
| --- | --- |
| `401` | Missing or invalid credential |
| `404` | Unknown slug, the app is not active, the role cannot open the app, the resolved scope is empty, or an app credential asked for another app |
| `422` | `?role=` on an app credential; `?role=` names a role the account does not hold or cannot resolve |

Every refusal is the one non-disclosing `404` — the body names nothing —
except the two `422` cases, which name the problem with the query
parameter.

:::tip
A grant on a doctype is enough to read its definition through
`GET /Api/core/DocType` — the app needs no `read core.DocType` grant.
For an app credential, that registry never shows more than this
endpoint: discovery is the authoritative source for the app's schema,
and it also carries the composition children of a reached doctype.
:::

## Troubleshooting

**The endpoint answers `404` and you expected a payload.**

Work through the list: the slug is misspelled, the app is `draft` or
`disabled`, the role misses a required grant action, or the resolved
scope is empty. With a user credential, try the app owner's role via
`?role=`.

**The endpoint answers `422` on an app token.**

App credentials pin their role. Drop the `?role=` parameter; sign in as
a user when you need another role's view.

**The `doctypes` map misses a doctype your app needs.**

The role the answer was resolved against does not reach that doctype.
Fix the role, or add the grant on the app — then fetch again.

## Related

- [Build apps with a coding agent](/build/apps/agents/coding-agents/) — the agent workflow; step 4 feeds the discovery payload to the agent.
- [Use the REST API](/build/apps/data/rest-api/) — the document routes the schemas describe.
- [The TypeScript SDK](/build/apps/data/sdk/) — typed calls, including `facet.discovery()`.
- [What an app can do](/build/apps/connect/what-an-app-can-do/) — grants and the effective scope behind the answer.
