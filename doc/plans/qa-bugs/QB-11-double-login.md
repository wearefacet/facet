# QB-11 — connexion double (CRM login vs Facet login)

- **Issue:** `06H2QB86GMMEA0BZMK0HR2HQX1`
- **Status:** OPEN (needs a product decision)
- **Severity:** medium (UX)
- **Verified against:** HEAD `a5bf798`, branch `0.2.5`

## Reported problem

After being logged out of Facet (e.g. the next morning), visiting `amplitude-crm.lovable.app` first
asks the user to log in to Facet. After Facet login, they are redirected to the Facet interface
automatically; they then have to go back to the CRM and log in again. The user wants one of:

1. A CRM login that also logs them into Facet.
2. A longer Facet session (like Gmail's "stay signed in for N days").
3. At least: the first (Facet) login should not redirect to the Facet page but leave them on the CRM
   login form.

## Verification

The flow is the standard OAuth authorization-code bounce, and it is the intended shape.

- The CRM (a separate OAuth client) sends the browser to `GET /OAuth/authorize`.
- `src/oauth/routes.cr` `register` → with no browser session, `redirect_to_login(env)` sends
  `/Login?redirectTo=<encoded /OAuth/authorize?…>`.
- `frontend/src/routes/Login/+page.svelte` `finish()` reads `redirectTo`, and because it starts with
  `/` and is not `/Login`, it does a **full-page** navigation back to the authorize URL. The comment
  there explains why (the OAuth bounce path is backend-owned).
- Then `GET /OAuth/authorize` (now authenticated) `redirect_to_consent` → `/OAuthConsent`, the user
  consents, the backend issues a code, and `OAuthConsent/+page.svelte` `followIssued` navigates to
  the client's `redirect_uri` with the code.

So the Facet login **does** return to the CRM. The "redirected to the Facet interface" the reporter
sees is the consent step (`/OAuthConsent`), which lives on the Facet origin. That is not a detour
that loses the CRM; it is the consent screen that the flow requires.

On session length: the browser session TTL is the refresh-token lifetime,
`config.dev.yml` `iam.jwt.refresh_token_ttl: 1209600` = **14 days**, sliding on each refresh
(`src/iam/redis_session.cr` `REFRESH_LIFETIME`). So "stay logged in" is already 14 days — roughly
Gmail-like. The morning logout suggests the refresh cookie or session was invalidated (cleared
cookies, an admin revocation, or the CRM opening its own top-level navigation that does not carry
the Facet cookie).

## Assessment

This is not a single bug; it is a flow-design question. Points 2 and 3 of the request are either
already true (14-day session) or contrary to the OAuth consent model (skipping consent). Point 1
("CRM login logs into Facet") is not how OAuth works — the user authenticates at the identity
provider (Facet), not the other way round.

## Next action — decide with the user

- **Confirm the 14-day session is in effect in production** (`refresh_token_ttl` in the deployed
  config). If it is shorter there, that is the real cause — raise it.
- **Check what actually logs the user out each morning** (cookie policy, `SameSite`, an admin
  revocation, or a per-app session delete). This is the highest-value investigation.
- If the team wants to reduce friction, the realistic options are: keep the 14-day sliding session,
  and/or remember the last consent (auto-approve a re-consent for the same app/role within a window)
  so the user does not re-consent daily. Auto-approval is a security decision — raise it, do not
  assume it.
- Do **not** implement "the Facet login leaves the user on the CRM form" (point 3): it would break
  the return path the OAuth flow depends on.
