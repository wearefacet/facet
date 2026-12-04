# F06-N1 — app service key silently fail-closed on grant∩role mismatch

- **Severity:** ⚪ low
- **Class:** silent fail-closed (misleading)
- **Verdict:** PARTIAL
- **Verified against:** branch `0.2.6` @ `a316357a` (source review, read-only)
- **Source:** `src/http/auth_handler.cr:524-550`, `src/app/api_keys.cr:199-241`, `src/rbac/grant_resolver.cr:43-64`, `src/rbac/grant.cr:284-297`

## Reported problem

An `app.App` grant `{fin.Note: write}` (write = create + update) with a service role that has only `create`: every API call with the issued key answers a uniform `401 "Authentication required"`, while `GET /Api/app/:id/api-key` still reports `active: true`, and nothing is logged. Adding `update` to the role fixes it.

## Verification

The fail-closed behavior holds, but the "nothing is logged" claim is wrong.

The issuance gate (`grant_intersection_gate`, `src/app/api_keys.cr:206`) refuses only an EMPTY grant ∩ role intersection. In the report's case the intersection holds `create`, so the key is issued. At request time, `role_usable?` (`src/rbac/grant_resolver.cr:43`) fails because `write` expands to required `create` + `update` (`src/rbac/grant.cr:294-297`) and the role lacks `update`. `build_api_key_auth_context` (`src/http/auth_handler.cr:524`) then returns nil → `401`.

However, `src/http/auth_handler.cr:530-533` logs a WARN naming the missing required actions, and `src/http/auth_handler.cr:542-545` logs a WARN for an empty intersection. Both WARNs exist at the report's commit (`a316357a`).

## Assessment

Partial. The fail-closed `401` and the silent issuance are real. The "nothing is logged" claim is wrong — a WARN names the missing action at runtime. The report's desired fix (a `422` at issue time for the required-action mismatch, like the connectivity-mismatch case) is still valid.

## Next action

Extend the issuance gate to refuse a required-action mismatch (not only an empty intersection), naming the missing action. Keep the runtime WARN.
