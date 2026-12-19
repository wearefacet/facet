---
title: Compose roles from templates
description: Bundle reusable right sets into role templates, compose roles from them, and update every composed role in one save.
type: how-to
audience: [admin, author]
features: [RBC-13]
verified_at: 35d690ca
sidebar:
  order: 4
---

Brightwater keeps five roles, and all five read companies and contacts the
same way. When the shared read block changes, Ravi edits five roles and hopes
he typed the same lines five times. A role template holds the shared block
once. Each role follows the template, and one save updates every role that
follows it.

A **role template** is a named bundle of permission lines and field tags. A
role that follows templates is **composed**: its rights are the server's
merge of its templates' rights. A role with hand-authored rights is
**custom**. Editing a template re-merges every composed role that follows it,
in one transaction, and active sessions pick up the change like any role
edit.

## When to use this

- Several roles share one block of rights, and you are tired of typing it
  once per role.
- A shared right must change in one place, not in every role that carries
  it.
- New roles should start from reviewed right sets instead of blank lines.
- A marketplace package ships right sets as templates — see
  [Install packages](/admin/apps-access/packages/).

## Before you start

- **The right page.** Open **Configure → Access → Role templates**. Reading
  the page needs the read permission on `iam.RoleTemplate`; without it the
  page states what is missing.
- **The guard.** The role authority guard applies — the same rule that
  governs role writes. See
  [Who can change roles](/admin/people/who-can-change-roles/).
- **Field tags.** A template carries `visible_tags` in the same per-doctype
  map a role carries. See
  [Hide a field from some roles](/admin/people/hidden-fields/).

## Steps

### 1. Create a template

On **Configure → Access → Role templates**, create a template. It carries:

| Field | Holds |
| --- | --- |
| `name` | The unique name, lowercase with underscores, for example `client_reader`. Immutable — the id is `iam.RoleTemplate.<name>`. |
| `label` | The display name the template picker shows. |
| `description` | The concern the template grants and its justification. |
| `permissions` | The permission lines, same shape as a role's. |
| `visible_tags` | The per-doctype field-tag map, same shape as a role's. |

Or create it through the API:

```sh
curl -k -X POST -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "client_reader",
    "label": "Client reader",
    "description": "Read access to companies and contacts, shared by every sales role.",
    "permissions": [
      {"action": "read", "on": "clients.Company"},
      {"action": "read", "on": "clients.Contact"}
    ]
  }' \
  "$(facet-cli host)/Api/iam/RoleTemplate"
```

A template carries no `level`, no `connectivity`, and no assistant budget —
those stay role powers. A template is never assigned to an account, and it
references no other template.

### 2. Compose a role from templates

In the role editor, use **+ Add template** and tick the templates the role
follows. A new role can start from the same picker with **+ Build from
templates**. The editor shows a **Built from** strip, and the picker shows
what each template adds against the current rights.

Save the role with the refs — the API form:

```sh
curl -k -X PATCH -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{"template_refs": ["client_reader"]}' \
  "$(facet-cli host)/Api/iam/Roles/iam.Roles.sales"
```

The server merges the templates into the role's `permissions` and
`visible_tags` and stores the result on the role. A role is composed or
custom, never both: a write that sets both `template_refs` and rights
answers `422`.

### 3. Edit a template and review the impact

Edit the template on the same page. The save opens an impact dialog first:
one row per composed role, with the member count, the lines and tags added
and removed, and a widens marker when the change grants more than the role
holds today. Confirm, and the save re-merges every composed role in one
transaction.

The dry run is also an API route:

```sh
curl -k -X POST -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{"permissions": [{"action": "read", "on": "clients.Quote"}]}' \
  "$(facet-cli host)/Api/iam/RoleTemplate/client_reader/impact"
```

The body resolves as a JSON merge patch over the stored template — missing
keys keep the stored content, `null` removes a key — so the preview reports
exactly what the save would land. Each entry in `roles` carries:

| Key | Holds |
| --- | --- |
| `role` | The composed role id, for example `iam.Roles.sales`. |
| `members` | The accounts that hold the role. |
| `lines_added` / `lines_removed` | The permission lines the merge would add or drop. |
| `tags_added` / `tags_removed` | The field tags the merge would add or drop. |
| `widens` | `true` when the change grants more than the role holds today. |

Active sessions and app tokens refresh through the normal role fan-out, so
a member who is signed in sees the change on their next request.

### 4. Turn a composed role custom — and back

Editing the rights of a composed role turns it **custom**: it keeps its
current rights but stops following its templates. The editor warns before
the write, and the role document records where its rights came from — the
refs, each template's revision, the actor, and the time. The role page shows
this provenance on its custom strip.

A custom role can follow its templates again with **Rebuild from
templates**: the editor asks for a confirmation, and the save replaces the
role's rights with the merged template rights at once. **Detach** does the
opposite — the role keeps its rights and stops following, with the same
confirmation.

### 5. Delete a template

A template no role follows deletes outright. A referenced template answers
`409` with the list of roles that follow it, and the dialog asks what
happens to them:

| Choice | What each role gets |
| --- | --- |
| **Detach them** | The role becomes custom and keeps its current rights. |
| **Remove it from them** | The role drops the template and re-merges its remaining templates. A role left with no template becomes custom with no rights, and its provenance records where its rights came from. |

## How composition works

The merge is a pure function of the templates, in the order `template_refs`
lists them:

| Input | Rule |
| --- | --- |
| `permissions` | The lines concatenate, then lines with the same `action` / `on` / `except` fold their scopes into one line. Folded scopes combine with OR. An unrestricted line collapses the folded line to unrestricted. |
| `visible_tags` | Per-doctype set union — the tags each template grants for a doctype path add up. |

Enforcement never reads a template. The rights stay materialized on the role
document, so the API, the audit log, and the permission manifest always show
the rights a request actually runs under.

## The authority ceiling

The role authority guard covers template writes. A template write is allowed
only when you could have written every line by hand: each line must be
implied by your own role's lines, and each tag must sit inside your own
tags.

One more bound applies: the **ceiling** — the highest level among the
composed roles that follow the template. A caller below the ceiling cannot
edit the template, because the edit would widen a role above them. The
refusal is the usual `403 Role authority refused this write`, and the impact
preview answers the same `403` as the save would.

## Troubleshooting

### The write answers `422 ambiguous_composition`

The write set both `template_refs` and rights. Send one or the other: refs
to compose, rights to author by hand.

### The write answers `422 unknown_template`

A ref names a template that does not exist. Check the spelling — template
names are lowercase with underscores.

### The delete answers `409`

Roles still follow the template. Choose **Detach them** or **Remove it from
them** in the dialog, or resolve the roles by hand and delete again.

### The write answers `403 Role authority refused this write`

Your role does not imply every line the template would grant, or the
template's ceiling sits above your level. Ask an administrator at or above
the ceiling to make the change.

### The templates page states it cannot load

The active role lacks the read permission on `iam.RoleTemplate`. Composed
roles also cannot show their merged rights or their built-from strip until
the grant is added.

## Related

- [Roles and permissions](/admin/people/roles-and-permissions/) — the role document and its fields.
- [Assign roles](/admin/people/assign-roles/) — put the roles on accounts.
- [Hide a field from some roles](/admin/people/hidden-fields/) — the `visible_tags` map a template carries.
- [Who can change roles](/admin/people/who-can-change-roles/) — the authority guard in full.
- [Install packages](/admin/apps-access/packages/) — packages ship templates and compose roles from them.
- Internals on GitHub: [rbac.md](https://github.com/wearefacet/facet/blob/master/doc/backend/rbac.md).
- [Roles: who sees and does what](/discover/how-it-works/roles/)
