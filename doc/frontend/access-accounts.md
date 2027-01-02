# Access accounts page

An admin surface at `/Configure/access/accounts` where an operator creates accounts,
creates standalone service accounts, bootstraps their first credential, reads each account's
sign-in state, and manages its sessions. Accounts are ordinary `iam.Account` documents, so
the listing renders the standard document stack; opening an account lands on the bespoke
account detail surface (see below), which replaces the DVT-only show page for accounts.

**Route:** `/Configure/access/accounts` (listing), `/Configure/access/accounts/{id}`
(detail)

**Source files:**

- `frontend/src/routes/Configure/access/accounts/+page.ts` — doctype resolution load
  (60s-TTL cached registry, shared with the live doctype routes)
- `frontend/src/routes/Configure/access/accounts/+page.svelte` — the page: header
  (**New account** and **New service account** buttons), Live/Deleted toggle, tab-less
  `ListView`, and the `NewServiceAccountDialog`
- `frontend/src/routes/Configure/access/accounts/[id]/{+page.ts,+page.svelte}` — the
  account detail route (loads one account, renders `AccountDetail` in the Configure shell)
- `frontend/src/lib/components/primitives/data/ListView.svelte` — the standard listing
  host (`showTabs={false}` here), with the shared filter toolbar, sorting, pagination,
  trash mode, and the QuickView peek
- `frontend/src/lib/components/features/admin/AccountDetail.svelte` — the bespoke account
  detail surface (four chapters)
- `frontend/src/lib/components/features/admin/AccountCredentialActions.svelte` — the
  credential action panel
- `frontend/src/lib/components/features/admin/AccountApiKeys.svelte` + `frontend/src/lib/iam/accountApiKeys.ts`
  — the service-account key panel and its client (list, create, revoke; uses the shared
  `NewApiKeyDialog` and `ApiKeyRevealDialog` from `frontend/src/lib/components/features/settings/`)
- `frontend/src/lib/components/features/admin/NewServiceAccountDialog.svelte` — the
  **New service account** dialog (name + role checkboxes)
- `frontend/src/lib/components/features/admin/AccountSessions.svelte` +
  `AccountSessionsSource.ts` — the operator session list and revoke
- `frontend/src/lib/components/features/admin/AccountActivity.svelte` +
  `accountActivity.ts` — the `iam.LoginEvent` activity timeline
- `frontend/src/lib/components/features/admin/TemporaryPasswordPanel.svelte` —
  reveal-once password panel, reused by the action panel

The page, the detail surface, the key panel, the new-service-account dialog, the session
list, and the activity timeline have co-located `.stories.svelte` whose `play` functions
assert the behaviour.

## Listing

The page mounts `ListView` with `showTabs={false}`: no saved-view strip and no
`core.CollectionView` CRUD affordances — the columns always come from the doctype's
fallback rule (flat scalar fields, cap 8): email, Display Name, Status (enum),
Default Role (reference), MFA Enabled, Must Change Password, Service Account, and
Organizational Unit. The `TableToolbar` (search box + filter chips) renders because
`ListView` passes the `doctype` definition and driver to `Table`: search runs over the
declared `search` template (`email`, `name`) via the bare `search` operator key;
filter chips come from the field operators (`email`, `status`, `organizational_unit`).

Trash mode rides the `?deleted=` URL param (same pattern as the live doctype listing
page): Deleted lists tombstones and renders a Restore action per row.

Row click opens the QuickView peek, whose header links to the edit form and to the
account detail page. There is no per-row action column — the account-specific actions
are on the detail page. The peek's "open full page" link targets
`/Configure/access/accounts/{id}` (through the `detailHref` prop `ListView` forwards to
`QuickViewHost`), so opening an account keeps the Configure shell instead of swapping to
the live app zone.

### New service account

The header carries a **New service account** button beside **New account**, gated on
`create` on `iam.Account`. It opens `NewServiceAccountDialog`: a **Name** field (up to
100 characters) and a **Roles** checkbox list loaded from the readable `iam.Roles`
documents (`GET /Api/iam/Roles?items=500`). At least one role is required; the submit
button reads **Create service account**.

The dialog calls `POST /Api/iam/service-accounts` with `{name, roles}`. The backend
checks the caller's authority over every selected role (`403` when a role sits above the
caller level) and creates the account as an `iam.Account` with `service_account: true`.
On success the dialog closes and the page navigates to
`/Configure/access/accounts/{id}` of the new account, where the key panel is ready. A
failure shows inside the dialog (`Could not create the service account`).

## Account detail surface

`AccountDetail.svelte` is the bespoke operator surface over one `iam.Account`. It is
hosted by two routes: the Configure route `/Configure/access/accounts/{id}` (inside the
Configure shell) and the live show route `/iam/Account/{id}` (the show route renders it
in place of the DVT when the doctype is `iam.Account`). One component serves both zones,
so there is a single account page.

The surface is chaptered (a sticky `ChapterNav` rail, the role-page pattern):

| Chapter | Content |
|---|---|
| Identity | The scalar and reference fields (email, name, organizational unit, status, service account, MFA, must-change-password, roles, default role) rendered through `DvtValue`, plus the federated identities |
| Credentials | `AccountApiKeys` when `service_account` is `true` (list, create, reveal once, revoke — see below), with the note `API keys for this machine identity.`; `AccountCredentialActions` (invite, temporary password, MFA reset) otherwise |
| Sessions | `AccountSessions` — the account's browser and app sessions |
| Activity | `AccountActivity` — the account's `iam.LoginEvent` rows, newest first |

The header carries the account name, email, and a **last active** stat — the maximum
`last_used` across the account's sessions, reported up by `AccountSessions` through its
`onsessions` callback (one session fetch, not two). The Edit button opens the standard
`DocumentForm` with `?from=` returning to the detail page.

## Service-account API keys

`AccountApiKeys` replaces `AccountCredentialActions` in the Credentials chapter when the
account has `service_account: true`. It renders the panel body only — the chapter owns
the section chrome. It reads `GET /Api/iam/accounts/:id/keys` on mount and when the
account changes, and reloads after every change.

Each row shows the key name, its display prefix, the pinned role, the created,
last-used, and expiry times (`RelativeTime`), and a status badge. A key with `revoked_at`
reads **Revoked**; a key past `expires_at` reads **Expired**; every other key reads
**Active**. The list never carries a secret. An empty list shows
`No API keys yet. Create one to let this service account call the Facet API.`

| Action | Calls | Visible when |
|---|---|---|
| **Create API key** | `POST /Api/iam/accounts/:id/keys` through the shared `NewApiKeyDialog` | `can('iam.Account', 'provision_credentials')`. The dialog offers the account's roles and preselects `default_role` when the account holds it, else the account's only role. The dialog fields are **Name**, **Role**, and **Expires** |
| **Revoke** | `DELETE /Api/iam/accounts/:id/keys/:key_id` | `can('iam.Account', 'provision_credentials')` and the key is not revoked. Confirms first (`confirm`, danger variant) |

On a successful create, the raw key opens once in the shared `ApiKeyRevealDialog`, the
list reloads, the host refreshes the account document (`onchanged`), and a toast reads
`API key created.`. On a successful revoke a toast reads `API key revoked.`. A failed
list read shows `Could not load the account's API keys` in place of the list; a failed
create or revoke shows its error inline. The backend re-checks every call on `read`
(list) and `provision_credentials` (create and revoke), plus the target-account ceiling.

## Sessions (detail page)

`AccountSessions` lists the account's browser and app sessions through
`GET /Api/iam/accounts/:id/sessions` and revokes one (`DELETE …/:session_id`) or all
(`DELETE …/sessions`). Each row shows the device (via `parseSessionDevice`), the IP, the
app id (for app sessions), the role, the creation time, and the last-used time. The bulk
action confirms first. The backend gates every call on `manage_sessions` on `iam.Account`
plus the target-account ceiling; the component renders the list unconditionally and fails
honestly on `403` when the active role lacks the grant (the "UI hints, backend decides"
doctrine).

## Activity (detail page)

`AccountActivity` reads the account's `iam.LoginEvent` rows through the standard
DataSource list route filtered on `account_id` (`listAccountActivity`), newest first,
capped at 50 rows. Each row shows the event (humanized), the free-text details, and a
relative time. No bespoke endpoint — `iam.LoginEvent` is an ordinary append-only doctype.

## Create and edit

The New button navigates to `/iam/Account/new`; Edit goes to
`/iam/Account/{id}/edit`. Both are the standard `DocumentForm` routes driven by the
doctype's `kind: form` template (fallback form when none exists). The backend create
hook in `data/seeds/iam.Account/script.lua` enforces the plan §4.6 status rule
server-side: a freshly created human account starts `pending` (even when `active` is
submitted), while service accounts and JIT-provisioned OIDC accounts (which carry
`federated_identities`) keep `active`. An explicit `suspended` / `disabled` status is
honoured.

The seeded `iam.Account.form` template renders input nodes for `email`, `name`,
`status`, `organizational_unit`, and `default_role` only. `roles` stays on the
assignments page, and the protected flags `mfa_enabled`, `must_change_pw`, and
`service_account` have no input node: `IAM::AccountFieldGuard` refuses them in a form
write.

On create, `DocumentForm` sends only the fields the rendered form shows.
`templateInputFields(view.template)` collects the field keys of the template's `input*`
nodes, and `filterFormValues(values, renderedKeys)` keeps only those keys from the
create bag (a fallback form keeps its visible editable fields instead). The create bag
is seeded with the definition's editable fields, including the boolean defaults
`mfa_enabled`, `must_change_pw`, and `service_account`; without the filter the create
payload would carry them and the field guard would answer `422`. Both helpers live in
`frontend/src/lib/doctype/formDiff.ts`.

A **created `iam.Account` always lands on its detail page**, even when the form carries
`?from=` (the listing's New button sets it). A new account has an unresolved bootstrap
— the invite lives on the detail page — so returning to the listing would hide the next
step (QB-09). `DocumentForm.navigateAfterSave` skips `returnHref` for an
`iam.Account` create.

## Credential actions

`AccountCredentialActions` renders at the **top** of the Credentials chapter on a human
account's detail page (a service account shows `AccountApiKeys` instead), so a freshly
created account shows its pending invite first. It
fetches the account's credential state once on mount
(`GET /Api/iam/accounts/credential-states?id=…`), derives the action labels from it,
and renders nothing when the active role holds no relevant permission.

| Action | Calls | Visible when |
|---|---|---|
| Send invite / Resend invite | `POST /Api/iam/accounts/:id/invite` | `provision_credentials` on `iam.Account`; not a service account. Label comes from `invite_pending`. Disabled with a `Resend in m:ss` countdown while `resend_available_at` is in the future (the invite cooldown) |
| Generate / Regenerate password | `POST /Api/iam/accounts/:id/temporary-password` | `provision_credentials`; not service, `suspended`, or `disabled` (the backend refuses those). Label comes from `has_password` |
| Reset MFA | `POST /Api/iam/mfa/disable` with `{account_id}` | `mfa_disable`, `mfa_enabled: true`, and not purely federated (`federated && !has_password` hides it — a federated account with a local password keeps it). Confirms before the POST |

A successful invite shows a toast (`Invitation sent to {email}`). The resend cooldown
mirrors the backend guard (`iam.invite_cooldown_seconds`, default 5 minutes): the button
is disabled with a live countdown until `resend_available_at` passes, so a reload or a
second tab cannot email twice. The backend stays the boundary — a racing second request
gets `429` and shows the error banner, not a duplicate email.

A successful action re-reads the credential state and calls `onchanged` (the host
route refreshes the document via `invalidateAll`). The temporary password is held in
memory only between the POST response and the panel close; on close the host clears
the value, so a regenerate always needs a fresh confirm-and-generate round.

All state-changing calls send `X-Requested-With: XMLHttpRequest` (the IAM CSRF rule).
Every action is a UI hint gated on the permission manifest through `can()`; the
backend re-checks each request. A failed state read degrades to `credential: null` —
the panel stays, and credential-dependent actions hide.
