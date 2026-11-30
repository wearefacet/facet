# QB-12 — Accès CRM rôle salesmanager

- **Issue:** `06H2SC0E7RRZ9VMXM6NBZ666HC`
- **Status:** OPEN (likely a configuration issue, not a code defect)
- **Severity:** medium (if it is a real gate)
- **Verified against:** HEAD `a5bf798`, branch `0.2.5`

## Reported problem

The reporter thinks it is a configuration error on their side:

- Created a new account on their personal email, gave it the `salesmanager` role.
- Set what a `salesmanager` may read / modify / delete in the CRM domain.
- Opened the CRM app's permissions to the max, then set everything to "aucun" (none).
- Still cannot log in to the CRM from the personal account (screenshot).

## Verification

The app login gate is strict and this matches the symptom. Two gates apply:

1. **Role usable with the app** — `RBAC::GrantResolver.role_usable?` (`src/rbac/grant_resolver.cr`)
   is **strict-ALL**: for every grant action marked `required: true` on every grant entry, the role
   must cover it. One missing required action ⇒ the role is not usable.
2. **Token exchange** — `src/oauth/token.cr` (lines ~186-198) rejects with
   `invalid_grant: "Role is no longer usable with this app"` when `role_usable?` is false, and also
   when the effective scope resolves empty.

The reporter "opened the app permissions to the max, then set everything to aucun". An app grant
entry with **no** granted action (or with required actions the role does not cover) makes the role
unusable. The screenshot is the login failure this produces.

This is consistent with a **configuration mistake**, not a code bug: the app's required actions and
the role's permissions must overlap completely. Setting the app to "none" removes the overlap.

## Assessment

Most likely NOT AN ISSUE (configuration). The gate behaves as designed: fail closed, opaque message.

## Next action — confirm, then improve the message

- **Reproduce** with the exact app grants and the `salesmanager` role permissions. Run
  `GrantResolver.missing_required_actions(app_scope, role)` (pure) against that pair to list the gap.
  If it returns entries, the config is the cause.
- **Close** the issue as "configuration: the app's required actions must be covered by the role;
  setting the app permissions to none removes the overlap."
- **Improvement (optional):** the login failure is opaque to the operator by design. Consider a
  server-side log line naming the missing required actions (the code already computes
  `missing_required_actions` for diagnostics) so an admin can see *why* a role was refused. Do not
  leak it to the end user.
