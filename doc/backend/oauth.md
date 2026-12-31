# OAuth App Authorization Server

OAuth 2.0 Authorization Code + PKCE flow for Facet-registered applications, with refresh-token rotation and revocation, and optional DPoP sender-constraining (RFC 9449). **Not** a general OAuth provider — the endpoints live under `/OAuth/...` and serve only apps whose definition lives in `app.App` (App System Phases 4 + 5).

## Source Files

| File | Role |
| --- | --- |
| `src/oauth.cr` | Namespace root (requires the modules below) |
| `src/oauth/authorize.cr` | `OAuth::Authorize` — parses/validates params, builds the consent payload, issues authorization codes |
| `src/oauth/logout.cr` | `OAuth::Logout` — validates the post-logout return address against the app's registered redirect URIs for RP-Initiated Logout |
| `src/oauth/client_info.cr` | `OAuth::ClientInfo` — `GET /OAuth/client-info` lookup: app slug → public client metadata (active apps only) |
| `src/oauth/client_store.cr` | `OAuth::ClientStore` — PostgreSQL registry of dynamically registered MCP public clients: `client_id` → registered `redirect_uris` |
| `src/oauth/code_store.cr` | `OAuth::CodeStore` — Redis-backed, single-use (Lua `HGETALL`+`DEL`), 60s TTL; issue writes the hash and TTL in one Lua script |
| `src/oauth/device_store.cr` | `OAuth::DeviceStore` — Redis-backed store for the RFC 8628 device authorization grant: hashed `device_code` record + `user_code` index, Lua-atomic approve/deny/redeem and guarded poll writes, 600s TTL (see [Device authorization grant (RFC 8628)](#device-authorization-grant-rfc-8628)) |
| `src/oauth/redirect_uri.cr` | `OAuth::RedirectUri` — the request-time match: app matching (`match?`: exact, the `*` loopback-port rule, and no-path entries) and exact MCP matching (`match_exact?`); `valid_shape?` / `https_or_loopback?` delegate to the shared rule in `Util::RedirectUri` |
| `src/oauth/token.cr` | `OAuth::Token` — verifies PKCE, consumes the code, creates an app `RedisSession`, issues the ES256 app JWT |
| `src/oauth/refresh.cr` | `OAuth::Refresh` — rotates an app or MCP session's refresh token; rejects session-kind mismatches; binds the grant to the issuing client; enforces the refresh floor (`REFRESH_FLOOR_S`); re-validates live state on every refresh |
| `src/oauth/rate_limiter.cr` | `OAuth::RateLimiter` — fixed-window `(client_id, IP)` rate limit on the token endpoint; counts the `authorization_code` grant only, refresh is exempt. Every hit repairs a missing TTL without extending a valid TTL. `check_ip` is the per-IP variant for unauthenticated endpoints (registration) |
| `src/oauth/register.cr` | `OAuth::Register` — RFC 7591 dynamic client registration for MCP clients: validates the client metadata, mints a public-client `client_id`, and persists it with its redirect URIs |
| `src/oauth/discovery.cr` | `OAuth::Discovery` — `GET /.well-known/oauth-authorization-server` metadata |
| `src/oauth/cors.cr` | `OAuth::Cors` — Kemal handler that mirrors registered `allowed_origins` on `/OAuth/*` and `/Api/*`; the WebSocket route consults the same cache for its `/Ws` origin allowlist |
| `src/oauth/origin_cache.cr` | `OAuth::OriginCache` — process-wide `origin → app_id` cache, lazy rebuild, `mark_stale` on `app.App` mutation events; skips stored origins that fail `App::OriginPolicy.owned?` |
| `src/app/origin_policy.cr` | `App::OriginPolicy` — the `allowed_origins` shape and ownership rules shared by the Lua hook, `OAuth::OriginCache`, and `OAuth::Authorize` |
| `src/oauth/routes.cr` | `OAuth::Routes` — `get`/`post` route registration on the Kemal router, including dispatch between `authorization_code` and `refresh_token` grant types |
| `src/oauth/dpop.cr` | `OAuth::DPoP` — RFC 9449 proof verification: JOSE header, signature, and the claim contract (`jti`, `htm`, `htu`, `iat`, `ath`) |
| `src/oauth/replay_cache.cr` | `OAuth::ReplayCache` — Redis single-use cache for DPoP `jti` values, keyed `(jkt, jti)`; also hosts `OAuth::HTU`, the configured-origin `htu` reconstruction |
| `src/http/auth_handler.cr` | `AuthHandler` — branches on JWT `typ: "app"` to build an app-scoped `AuthContext`; enforces the DPoP gate on `cnf`-bound tokens |
| `src/iam/jwt.cr` | `IAM::JWT` — gains `APP_TOKEN_TYP = "app"` and `build_app_payload` |
| `src/iam/redis_session.cr` | `IAM::RedisSession` — gains `app` field, `create_app_session`, `delete_app_sessions`, `list_account_app_sessions` (Phase 5). App sessions also store the issuing `client_id` — see [Client binding on app refresh tokens](#client-binding-on-app-refresh-tokens) |
| `src/iam/routes.cr` | `IAM::Routes` — gains the three `/Api/iam/sessions*` revocation endpoints (Phase 5) |
| `src/event/subscriber/app_cache.cr` | `Event::Subscriber::AppCache` — `PSUBSCRIBE fanout:app.App:*` listener that calls `OAuth::OriginCache.mark_stale` |

## Redis client ownership

OAuth per-call stores use `Facet::Redis.with_client`.
This includes authorization codes, device grants, rate limits, and DPoP replay checks.
The helper closes each fresh client on normal return and on exception.
Do not retain the yielded client after the block.

A long-lived owner keeps its own client and closes it explicitly. See [`iam.md`](iam.md) → `Facet::IAM::RedisSession` for the shared ownership rule.

## Endpoints

| Method + Path | Auth | Purpose |
| --- | --- | --- |
| `GET /OAuth/authorize` | Browser session (cookie or `Authorization: Bearer …`; a browser-session token only — an app, preview, or `aud` token is refused) | Render the consent screen — app metadata + the account's usable roles + the resolved effective scope per role. Never issues a code. **No session → 302 to `/Login?redirectTo=…`** with the original authorize URL embedded; the login flow returns the user here after sign-in. **Browser navigation (`Accept: text/html`) → 302 to `/OAuthConsent?<authorize params>`**, the frontend route that renders the consent UI. **JSON fetch (`Accept: application/json`) → the consent payload** the frontend consumes. |
| `POST /OAuth/authorize` | Browser session (browser-session token only) | Consent confirm. Body carries the authorize params + the elected `role`. Issues a 60-second single-use authorization code. **No session → 303 to the login page** (same `redirectTo` embedding — 303 so the browser re-issues a GET, never a POST, at the login URL). |
| `GET` / `POST /OAuth/logout` | Public (`AuthHandler::PUBLIC_ROUTES`); reads the browser session itself | RP-Initiated Logout: ends the Facet browser session, clears the `auth_token` / `refresh_token` cookies, and 302-redirects to `post_logout_redirect_uri` (an app's registered `redirect_uris` entry) with `state` appended. Missing `client_id`, unknown/inactive app, or an unregistered return address answers the RFC 6749 error body and never redirects. No return address → 302 to `/Login`. See [RP-Initiated Logout](#rp-initiated-logout). |
| `POST /OAuth/token` | Public (PKCE-protected) | Token endpoint. `grant_type=authorization_code`: verifies PKCE, consumes the code, returns the app JWT — counted by `OAuth::RateLimiter`. `grant_type=refresh_token`: rotates the app (or MCP) session — exempt from the counter, guarded by the refresh floor. The app path must also present the `client_id` bound at issuance (see [Client binding on app refresh tokens](#client-binding-on-app-refresh-tokens)). `grant_type=urn:ietf:params:oauth:grant-type:device_code`: polls a device authorization (see [Device authorization grant (RFC 8628)](#device-authorization-grant-rfc-8628)); exempt from the `authorization_code` rate limiter — the poll `interval` + `slow_down` rule is its guard. Both return the same body shape: `access_token`, `token_type`, `expires_in`, `refresh_token`. `token_type` is `"DPoP"` when the request carried a verified `DPoP` proof, `"Bearer"` otherwise (see [DPoP sender-constrained tokens](#dpop-sender-constrained-tokens-rfc-9449)). No `scope` member — the server advertises no scope vocabulary (`scopes_supported: []`), so the optional member is omitted (RFC 6749 §5.1); a non-string `scope` breaks spec-compliant clients (opencode, the MCP SDK). |
| `POST /OAuth/device_authorization` | Public (`AuthHandler::PUBLIC_ROUTES`) | RFC 8628 step 1 — the CLI presents its `client_id` and receives `{device_code, user_code, verification_uri, verification_uri_complete, expires_in, interval}`. `verification_uri` is `<base_url>/OAuthDevice`; `verification_uri_complete` adds the `user_code` query. Rate limited per IP. Every client-resolution failure — unknown `client_id`, non-active app, slug outside `Device.ALLOWED_SLUGS` — answers the same `400 unauthorized_client` body: the endpoint never discloses which check failed. |
| `POST /OAuth/device/lookup` | Browser session | The browser leg: the frontend posts the typed `{user_code}` and receives the consent payload — the same builder `GET /OAuth/authorize` serves with `Accept: application/json` (app metadata, usable roles, effective scope per role) — plus `requester_ip`, `requester_ua`, and `expires_at`. Unknown, expired, and already-used codes all answer the same `404 {"error": "invalid_user_code"}`. Failed code resolutions are counted per IP and per account (10 per 600 s) — the budget is shared across lookup, approve, and deny — then `429`. Unauthenticated → `401`. |
| `POST /OAuth/device/approve` | Browser session + CSRF | Consent confirm for the device grant: `{user_code, role}`. The election is validated with the same rules as `POST /OAuth/authorize` (`role_usable?`), then the record flips to approved through the store's atomic single-decision script. `204`; a role the account does not hold → `422 invalid_role`; a second decision of any kind → `409 already_decided`; an unresolvable code counts against the shared failed-code budget (`429`). Writes the `device_authorization_approved` login event. |
| `POST /OAuth/device/deny` | Browser session + CSRF | Consent refusal: `{user_code}`. Marks the record denied through the same atomic script; `204` and the `device_authorization_denied` login event. An unresolvable code counts against the shared failed-code budget (`429`). The denial is final for the record's TTL — every later CLI poll answers `access_denied`. |
| `POST /OAuth/register` | Public (`AuthHandler::PUBLIC_ROUTES`) | RFC 7591 dynamic client registration for MCP clients. Validates the client-metadata JSON, mints an opaque public-client `client_id`, and persists it with its redirect URIs. Rate limited per IP. See [Dynamic client registration](#dynamic-client-registration). |
| `GET /OAuth/client-info?slug=…` | Public (`AuthHandler::PUBLIC_ROUTES`) | Client metadata for first-party CLI clients — the CLI resolves its `client_id` by app slug before it starts the PKCE flow. Active apps only; every failure path returns `404 {"error": "unknown_client"}`. |
| `GET /.well-known/oauth-authorization-server` | Public | Discovery metadata for off-the-shelf OAuth client libraries. |

### Login redirect contract

The unauthenticated bounce is a **relative** `Location: /Login?redirectTo=<encoded authorize URL>` — same-origin by construction. The backend never names the frontend's address: in dev the Caddy proxy (`caddy/Caddyfile`) serves both surfaces on one origin, and in production a reverse proxy does the same. No `frontend_url` config key exists.

The embedded target is guarded by `OAuth::Routes.safe_return_to?`: only a path-absolute URL whose path is exactly `/OAuth/authorize` is accepted. Scheme-relative (`//host`), absolute URLs to any origin, other paths, and control characters are rejected with `400` — no open redirect. The guard is a backstop: the target is built from the request itself today, but the contract is pinned so a future change sourcing the target from client input cannot silently open a redirect hole.

The frontend consumes the `redirectTo` param on both entries into `/Login`. After sign-in, `routes/Login/+page.svelte` navigates back to the authorize URL and the consent flow proceeds normally. When a request re-enters `/Login` with a live session — back button, Safari session restore, a refresh, or the client bounce of a failed post-login call — the session guard in `frontend/src/hooks.server.ts` 303s straight to the embedded authorize URL (`safeRedirectTarget` in `lib/loginRedirect.ts`) instead of dropping the target to the workspace (see `doc/frontend/workflow.md` → Post-login redirect).

**The login page never honours a live session.** The bounce above sends an unauthenticated visitor to `/Login`; a browser that still holds a session cookie would otherwise skip the credential and MFA steps and return straight to the application, so the user never approves the app and must start over. On mount, `routes/Login/+page.svelte` asks `mustDiscardSessionAtLogin()` (`frontend/src/lib/auth.svelte.ts`): an access token with more than `STALE_SESSION_THRESHOLD_S` (300) seconds left, or no tracked expiry at all (a fresh page load starts with `null` although the cookie session is live), counts as an active session, and `discardSessionForLogin()` ends it server-side through `POST /Api/iam/logout` before the credentials form renders. A session that is about to expire is discarded by the same call. This makes every `/OAuth/authorize` bounce require a fresh sign-in.

### RP-Initiated Logout

A browser app signs its user out of Facet by sending the browser to `GET /OAuth/logout` (a form POST with the same parameters is accepted too). The Facet browser session is a separate cookie session on the Facet origin, so an app cannot clear it; the redirect endpoint is the supported path (the SDK exposes it as `oauthBrowser().signOut()`).

The contract:

- **`client_id`** is required whenever a return address is presented. It resolves to an active `app.App`; an unknown or inactive app answers `400 invalid_client`.
- **`post_logout_redirect_uri`** is optional but, when present, must match one of the app's registered `redirect_uris` (`OAuth::RedirectUri.match?`). An unregistered URI answers `400 invalid_request` and is never followed — the same no-open-redirect rule as `/OAuth/authorize`. `redirect_uri` and `return_to` are accepted as aliases.
- **Session teardown.** The route verifies the browser-session token (`typ: "access"`, no `aud`; an app or preview token is refused), deletes the Redis session through `IAM::Logout.call` (which writes the `logout` LoginEvent), clears both session cookies, and redirects. A visit with no live session is idempotent: it still clears the cookies and redirects.
- **`state`** is echoed as a query parameter on the return address, form-encoded (OIDC RP-Initiated Logout semantics).
- **No return address** → 302 to the local `/Login` page.
- Discovery advertises `end_session_endpoint` = `<issuer>/OAuth/logout`.

The consent payload (`GET /OAuth/authorize` and `POST /OAuth/device/lookup`) also carries an `account` block (`{id, email, display_name}`). The consent screen names the signed-in account and offers **Not you? Sign out**, which ends the browser session through `POST /Api/iam/logout` and returns to `/Login?redirectTo=<authorize URL>` so the next account lands on the same consent request.

### Consent hand-off contract

An authenticated browser navigation to `GET /OAuth/authorize` is handed to the frontend consent route. The backend content-negotiates on `Accept`:

- **`Accept: text/html`** (browser navigation) → `302 Location: /OAuthConsent?<authorize params>`. The redirect is **relative** and same-origin by construction, mirroring the `/Login` bounce — the backend never names the frontend's address.
- **`Accept: application/json`** (the frontend's own fetch) → the consent JSON payload, unchanged.

`/OAuthConsent` is a SvelteKit route (`frontend/src/routes/OAuthConsent/`). Its `+page.ts` re-fetches `GET /OAuth/authorize` with the same query and `Accept: application/json`, then renders `ConsentScreen`. The load returns the authorize query as `authorizeQuery`; the page builds its confirm POST from that value and never reads `page.url`. Before SvelteKit hydration completes, the client-side page store still holds its placeholder URL (`a:`), so a submit in that window would POST an empty query and the backend would answer `invalid_request: Missing 'client_id'`. A load receives the resolved URL on the server and on the client. On Authorize the page POSTs the elected role back to `/OAuth/authorize` and follows the returned `redirect_uri?code=…&state=…` so the OAuth client receives the code. The screen renders no Authorize control until the load has delivered a consent or MCP payload, so there is no scope to submit before the payload lands. The route uses an uppercase first segment, so it does not collide with the lowercase domain space, and Caddy's `/OAuth/* → backend` rule does not intercept it because the SPA path is one word (`/OAuthConsent`), not the `/OAuth/` prefix.

**Field naming asymmetry:** the consent JSON payload lists each electable role under `role_id` (the qualified `iam.Roles.<name>` reference), while the confirm POST carries the election in a `role` field — with the same qualified value. A wrong or malformed value answers an `access_denied` redirect — the shape is correct, but a hand-rolled client must POST `role: "iam.Roles.admin"`, not `role_id`.

### Client-info endpoint

`GET /OAuth/client-info?slug=…` (`OAuth::ClientInfo`) answers the question a first-party CLI must resolve before it can start the PKCE flow: which `client_id` belongs to the app registered under this slug. The lookup is a live `app.App` projection read by `content->>'slug'` (tombstones excluded). Only an app whose `status == "active"` **and** whose content carries a non-empty `client_id` resolves; the response is `{slug, client_id, name, client_type}` with `name` sourced from the app's `name` field.

Every other path — unknown slug, missing `slug` param, draft or disabled app, content without `client_id` — returns the identical `404 {"error": "unknown_client"}` body. The endpoint therefore never discloses the existence of a non-active registration.

### Dynamic client registration

`POST /OAuth/register` (`OAuth::Register`) implements RFC 7591. The MCP authorization spec requires an MCP client to self-register before it starts the PKCE flow, and discovery advertises the endpoint as `registration_endpoint` — without that member a spec-compliant client stops at discovery. The endpoint answers without a session or an app registration; it persists the client row in `oauth_clients` (`OAuth::ClientStore`, migration `0018_oauth_clients.sql`).

**Persisted redirect binding.** Registration stores `client_id`, `redirect_uris`, `client_name`, and `issued_at` in `oauth_clients`. The MCP branch of `Authorize` looks up the presented `client_id` at consent (`build_mcp_consent`) and again at code issue (`issue_mcp_code`): an unknown client answers `400 invalid_client`, and the presented redirect URI must pass the shared shape rule and match one of the registered `redirect_uris` through `OAuth::RedirectUri.match_exact?` (exact scheme, host, port, and path, with only the explicit `*` loopback-port exception; an empty or root registered path stays exact and never wildcards another path). A mismatch answers `400 invalid_request` — a JSON request error, never a redirect (S7). PKCE and the code's `client_id` / `redirect_uri` bindings remain defense in depth.

The contract:

- **Request** — a JSON client-metadata document (RFC 7591 §2). `redirect_uris` is required; every entry must pass the shared shape rule (`Util::RedirectUri.valid_shape?`, through `RedirectUri.valid_shape?`): `https` on any host, or `http` on a loopback host only (`localhost`, any `*.localhost` subdomain, `127.0.0.1`, `::1`), the `*` loopback-port form included. `token_endpoint_auth_method` must be `none` when present. `grant_types` / `response_types` must sit inside the supported set. Unknown members are ignored.
- **Response** — `201` with `client_id` (`Random::Secure.urlsafe_base64(32)`), `client_id_issued_at`, the echoed `redirect_uris`, `token_endpoint_auth_method: "none"`, the supported `grant_types` / `response_types`, and `client_name` when provided. No `client_secret` — public clients only.
- **Errors** — RFC 7591 §3.2.2: `invalid_redirect_uri` for an unusable redirect entry, `invalid_client_metadata` for every other violation, rendered through the shared RFC 6749 §5.2 error body.
- **Rate limit** — `OAuth::RateLimiter.check_ip` counts registrations per IP (scope `register`), same window and cap as the token counter. Behind a reverse proxy every caller shares the proxy's remote address, so one bucket serves the whole proxy; a registration is a rare, human-paced event, and the counter bounds request pressure only.
- **Bounded registry** — `OAuth::ClientStore` keeps at most `ClientStore::MAX_CLIENTS` (1,000) rows. `create` runs the eviction and the insert in one transaction: it deletes the oldest registrations (`ORDER BY issued_at DESC, client_id DESC`, rows beyond the newest cap minus one), then inserts the new row. The table therefore cannot grow without limit. The per-IP rate limit remains the request-pressure guard.

CORS on the endpoint mirrors the token endpoint: the request `Origin` must be registered on some `app.App.allowed_origins`. A web-hosted MCP client has no registered origin and is not a supported client shape; native clients (opencode, MCP Inspector) make no CORS check.

### Refresh floor and rate-limit scope

The token endpoint serves two grants with different pacing, so each gets its own guard:

- **`authorization_code` — rate-limited.** `OAuth::RateLimiter` counts exchanges per `(client_id, IP)` in a fixed 5-minute window (cap 30): the first hit sets the TTL, every later hit repairs a missing TTL, and a valid TTL is not extended. The counter resets when the window ends. A fixed window admits up to twice the cap across a boundary — harmless here, because PKCE, single-use codes, and refresh rotation carry the real protection. An exchange is a one-shot, interactive event an abuser can hammer. The registration endpoint uses the same window and cap through the per-IP `check_ip` variant. The `IP` in both keys is the resolved client IP (`Util::ClientIp`, see [`util-client-ip.md`](util-client-ip.md)) — the socket host, or the `X-Forwarded-For` hop the routes trust when the peer is a configured trusted proxy. Behind a proxy that is not on `trusted_proxies`, every caller shares the proxy address and funnels into one bucket.
- **`refresh_token` — floor-guarded, exempt from the counter.** Refresh runs on a clock: CLIs and agents renew on a schedule. Counting refreshes would starve long-lived sessions and burst a legitimate client the moment its access token expires.

The floor: `OAuth::Refresh` rejects a refresh presented sooner than `REFRESH_FLOOR_S = 10` seconds after the session's current refresh token was issued, with `429 {"error": "slow_down"}`. The client backs off and retries. The stamp lives on the session — `IAM::RedisSession.refresh_issued_at`, written at session creation and re-written at every rotation. A missing or unparseable stamp fails open.

The floor applies on both refresh paths — the app path (`Refresh.call`) and the MCP path (`Refresh.call_mcp`). It is a pacing guard, not a revocation: the session survives a `slow_down`, and rotation + reuse detection + live-state re-validation stay the enforcement points.

**Non-browser sessions refresh only here (S2).** App and MCP sessions refresh through `OAuth::Refresh`, never through `POST /Api/iam/refresh`. The IAM route refuses any session whose explicit `kind` is not `browser` with `403` before any rotation, because it would mint the account's whole role instead of the app ceiling (grant ∩ role) or bypass the MCP audience. `OAuth::Refresh` rejects a session whose `kind` is not its own (`app` on `Refresh.call`, `mcp` on `Refresh.call_mcp`) and leaves the session intact. App sessions pin the role and re-validate the grant; MCP sessions pin the role, the audience, and the client binding.

### Client binding on app refresh tokens

An app refresh token is redeemable only by the client that exchanged the code. `OAuth::Token.call` stores the verified `client_id` on the app session — `IAM::RedisSession.create_app_session` takes it as a required parameter and writes the `client_id` hash field; the `Session` record carries it. The `refresh_token` grant must present the same value:

- **Missing `client_id`** — `401 {"error": "invalid_grant", "error_description": "Missing 'client_id'"}`.
- **A different `client_id`** — `401 {"error": "invalid_grant", "error_description": "Refresh token is not bound to this client"}`.

The binding check runs before the refresh floor and before reuse detection. A wrong-client attempt therefore never revokes the session it names: the check answers `401` and the session stays live — a correct-client refresh right after succeeds. Reuse detection stays reserved for a presented `refresh_id` that matches neither the current nor the previous value.

The MCP refresh path (`Refresh.call_mcp`) is client-bound in the same way: `RedisSession.create_mcp_session` stores the issuing `client_id` together with the pinned `audience` (the MCP resource identifier) and `kind: mcp`; refresh requires the same `client_id` and refuses a different kind, a missing audience, or a changed role. It revalidates the account, the held role, and the role's `mcp` channel only. Browser sessions carry an empty `client_id`; their refresh path (`IAM::Refresh`) never consults it.

## Device authorization grant (RFC 8628)

The device grant serves `facet-cli` on hosts that hold no browser — a container, an SSH session, a cloud sandbox. The CLI requests a device code, the user opens a URL on any device, types the user code, elects a role on the normal consent screen, and approves. The CLI then polls the token endpoint and receives the same app session the authorization-code flow issues. The user code never reaches the CLI, and the browser needs no network path to the CLI host.

**Admission is allowlisted.** `OAuth::Device.ALLOWED_SLUGS` names the slugs that may start the flow — `{"facet-cli"}` for v1. The app must also be `active` and a `public` client. A per-app flag on `app.App` is the next step when a second client needs the grant; until then the set stays a constant, so no doctype schema change rides on it. The MCP branch of the authorize flow does not apply: a `resource` parameter on the device authorization request answers `invalid_target`.

**Store** — `OAuth::DeviceStore` (`src/oauth/device_store.cr`), Redis, same style as `OAuth::CodeStore`:

- **`device_code`** — 32 random bytes, base64url. The record key is `oauth_device:<sha256(device_code)>`; only the digest lands in Redis, so a Redis dump holds no usable device code. The raw value goes to the CLI only.
- **`user_code`** — 8 characters from `BCDFGHJKLMNPQRSTVWXZ` (20 letters, no vowels, no look-alikes), displayed as `XXXX-XXXX`. The index key `oauth_user_code:<CODE>` (uppercase, dash removed) maps the typed code to the record key. Allocation retries on a collision (`USER_CODE_ATTEMPTS`), and a store that cannot allocate raises instead of overwriting another request's index.
- **Lifetime** — both keys carry the same TTL: `Device::DEVICE_CODE_TTL_S` (600 s). The endpoint returns `interval` = 5 s.
- **One decision** — `approve` and `deny` run Lua scripts that fire only while the status is `pending`; a second decision of either kind returns false and the route answers `409 already_decided`.
- **Single-use approval** — `redeem` requires `status = approved` and deletes both keys in the same atomic step. The loser of two concurrent redeems answers `nil`, and the token endpoint reports `expired_token`.
- **Denial is final for the window** — a denied record stays until the TTL ends, so every later poll answers `access_denied`, not a misleading `expired_token`.

The record carries `client_id`, `app_id`, `status`, the normalized `user_code`, `created_at`, `interval`, `last_poll_at`, and the requester fields (`requester_ip`, `requester_ua`) captured at authorization time — the approval page shows them. `record_poll` and `slow_down` check that the record still exists inside their Lua scripts. A record that expires after the token endpoint reads it answers `expired_token`; the write does not recreate a partial hash. A live poll preserves the current TTL.

**Token branch** — `dispatch_token_grant` hands `grant_type=urn:ietf:params:oauth:grant-type:device_code` to `Token.device_grant`. The request must carry the `device_code` (`invalid_request` when missing) and the `client_id` that started the flow (`invalid_grant` on a mismatch). The record state decides the answer:

| Record state | Answer |
| --- | --- |
| `pending`, poll sooner than `interval` since `last_poll_at` | `slow_down` — the stored interval grows by `DeviceStore::SLOW_DOWN_STEP_S` (5 s) per RFC 8628 §3.5 |
| `pending`, otherwise | `authorization_pending` — `last_poll_at` is stamped |
| `denied` | `access_denied` |
| `approved` | `redeem`, then issue the session |
| missing or expired | `expired_token` |

The issue path is the **same code** the authorization-code flow runs after code consumption — `Token.issue_for_app`: live account check (the account must exist and be `active`), held-role check (the elected role must still be assigned), grant revalidation against the app's current grants, `role_usable?`, effective scope not empty, `RedisSession.create_app_session`, DPoP binding through `verify_issuance_binding` when a proof is sent, `issue`. App-session creation writes the primary hash and account/app indexes with aligned TTLs in one Lua script. A disabled or missing account or a removed role answers `invalid_grant`. Errors use the shared RFC 6749 error body (`{error, error_description}`, 400). The `authorization_code` rate limiter does not count the device grant — the `interval` + `slow_down` rule is its pacing guard.

**Discovery** — `OAuth::Discovery` advertises `device_authorization_endpoint` and lists the device grant URN in `grant_types_supported`.

**Audit and sessions** — approve and deny write `device_authorization_approved` / `device_authorization_denied` login events through `IAM::Helpers.write_login_event`, with the app, the elected role, and the requester IP and user agent. The session created at redeem behaves like any app session: it shows in `GET /Api/iam/sessions` and the user can revoke it.

**Frontend** — the browser leg is the SvelteKit route `/OAuthDevice` (`frontend/src/routes/OAuthDevice/`), same naming rule as `/OAuthConsent`: one uppercase word, so Caddy's `/OAuth/*` proxy rule does not intercept it. The page shows the code entry step, then the consent view (app metadata, role election, effective scope) with the requester IP and user agent above it, then the result. An unauthenticated visitor is sent to `/Login?redirectTo=/OAuthDevice?user_code=…`. The page never auto-approves: even a pre-filled code needs an explicit **Continue**, and the approval needs an explicit role election.

**Security notes** — the classic device-grant attack is phishing: an attacker starts a flow and sends the verification link to a victim. The mitigations here are structural: the consent screen always shows and needs an explicit role election; the page names the requester IP and user agent with a warning; codes live 10 minutes and redeem is single-use; the grant serves `facet-cli` only; both decisions land in the audit log; the resulting session is revocable. There is no "remember this device" path and no silent approval. User-code brute force is bounded by the alphabet (20^8 ≈ 2.56 × 10^10), the small live set, the per-account and per-IP failed-code limit shared across lookup, approve, and deny, and the identical 404 body for every failure. A stolen `device_code` buys little: only its hash is stored, redeem is single-use and `client_id`-bound, and DPoP binding applies when the CLI sends a proof.

## App JWT claims

The token endpoint signs an ES256 JWT (same backing key as the browser-session access token). Claims:

| Claim | Value |
| --- | --- |
| `sub` | The account id (ULID) |
| `sid` | A fresh opaque id — not a `RedisSession` session id. App sessions are independent from the browser session that authorized them. |
| `role` | The elected role name (a real `iam.Roles.name`), unmodified |
| `app` | The `app.App` projection id |
| `typ` | `"app"` (vs `"access"` for browser-session tokens) |
| `cnf` | Present only on a DPoP-bound token: `{"jkt": "<RFC 7638 thumbprint of the proof's P-256 public JWK>"}` (RFC 7800) |
| `iat`, `exp`, `jti` | Standard JWT bookkeeping; TTL is `iam.jwt.access_token_ttl` (default `900` seconds) |

The token response carries that TTL as `expires_in` (`Token::Issued#expires_in`,
`Refresh::Issued#expires_in` — both read `IAM::JWT::ACCESS_TOKEN_EXP`, the
same `iam.jwt.access_token_ttl` value that sets `exp`). The value is a
number, not a string. The access token is not renewed: the client refreshes
before `expires_in` elapses, or the next API call answers `401`.

On every protected API request, `AuthHandler` reads the `app` claim, re-loads the `app.App` projection (gates on `status == "active"`), resolves the grant through `GrantResolver.resolve`, and constructs an `AuthContext.app_scoped`. The grant is **never** cached on the token; it is re-resolved from live `app.App` content so a grant change takes effect immediately for the next request — no token re-issuance needed.

## DPoP sender-constrained tokens (RFC 9449)

The token endpoint sender-constrains the issued JWT when the client presents a DPoP proof. The proof binds the token to one asymmetric key: stolen token bytes alone cannot call the API — the thief also needs the private key, and every API call additionally proves possession with a fresh, single-use proof JWT. Presenting a proof is **optional** at issuance (a proof-less exchange yields a plain bearer token), but a bound token **fails closed** at the API: `Authorization: Bearer …`, a missing proof, or a wrong proof all answer `401`. The scheme gate is symmetric (B-338): an unbound token presented under the `DPoP` scheme answers `401` too — the token is a bearer token, and the server challenges with `WWW-Authenticate: Bearer` so the client corrects its scheme. The MCP branch enforces the same binding: an MCP access token issued with a verified proof embeds `cnf.jkt`, each refresh keeps it, and `POST /Api/_mcp/:role_slug` verifies the proof before dispatch; an MCP token issued without a proof stays a bearer token.

### Issuance — proof at the token endpoint

Send the proof in a `DPoP` header on `POST /OAuth/token` (CORS declares the header). The proof is an ES256 JWT:

- **JOSE header** — `typ: "dpop+jwt"`, `alg: "ES256"`, `jwk`: the **public** P-256 EC key as a JWK. Members of the private JWK form (`d`, and other secret material) make the proof invalid.
- **Payload** — `jti` (non-empty random value), `htm: "POST"`, `htu` (the token URL — see [`htu` pinning](#htu-is-pinned-to-the-configured-origin) below), `iat` (unix seconds). No `ath` — the access token does not exist yet, and a proof that carries one is rejected.

On success the response carries `token_type: "DPoP"` and the access token embeds `cnf.jkt` (the RFC 7638 thumbprint of the proof's key). The session stores the same thumbprint, so **every refresh of a bound session requires a fresh proof with the same key** (`htm: "POST"`, the token URL, `iat`, `jti`; still no `ath`). A refresh without a proof, with a different key, or with a replayed proof revokes the session and answers `invalid_grant`.

A failed proof at the token endpoint answers `400` with the RFC 6749 §5.2 body and issues nothing: `invalid_dpop_proof` for structural/signature failures (malformed JWT, wrong `alg`/`typ`, bad signature), `private_key_in_jwk` when the proof's `jwk` header carries private key material (a `d` member or another private-key member), `invalid_claim` for payload violations (`jti`/`htm`/`htu`/`iat`/`ath`) — e.g. `400 {"error": "invalid_claim", "error_description": "DPoP htu mismatch: expected …, got …"}`. RFC 9449 names `invalid_dpop_proof` as the general failure code for an unacceptable proof; this server emits the more specific `private_key_in_jwk` for that one failure.

The token endpoint verifies the proof before it consumes the authorization code. A failed proof does not consume the code — the client can correct the proof and exchange the same code again. A `client_id`, `redirect_uri`, or PKCE mismatch still consumes the code (deliberate anti-phish defense). A proof that fails verification never reaches the replay cache, so a corrected retry may reuse the same `jti`.

**Browser (SPA) clients: the DPoP key must stay alive across the redirect round trip** — `/Login` → `/consent` → the callback. The client generates the key before the bounce and must keep it (a `sessionStorage` JWK or an equivalent). A lost key gives a `401` with no hint.

### Presentation — proof on every API call

A bound token must ride the `Authorization: DPoP <access_token>` scheme, with a fresh proof JWT in the `DPoP` header on **every** request:

- **Payload** — `jti` (new value per request), `htm` (the request method, uppercase), `htu` (the configured origin plus the request path — no query, no fragment; see below), `iat`, and `ath`: `base64url(SHA-256(access_token))` (RFC 9449 §7). `ath` is **required** on API calls; the server recomputes it from the presented token and compares.
- `jti` values are single-use. The replay cache is Redis-backed, keyed `(jkt, jti)`, with a TTL derived from the `iat` acceptance window (future + past tolerance plus a propagation margin), so a proof accepted once cannot be re-accepted while it is still inside the window. A replayed proof answers `401`.
- `iat` is accepted inside an asymmetric skew window: `iam.jwt.dpop_iat_future_tolerance` (default 10 s) into the future, `iam.jwt.dpop_iat_past_tolerance` (default 30 s) into the past.

Three presentations fail closed by design:

- `Authorization: Bearer <bound token>` — the downgrade path is closed by construction. The scheme itself must be `DPoP`.
- `Authorization: DPoP <unbound token>` — the reverse mismatch. An unbound token is a bearer token; the DPoP scheme names a credential type that does not exist for it. The strict gate answers `401` and challenges with `WWW-Authenticate: Bearer` (B-338).
- Bound token in the `auth_token` cookie (or a WebSocket subprotocol) — those transports cannot carry a proof, so a bound token never authenticates through them.

The API answers `401 {"error": "Authentication required"}` on every DPoP failure — missing proof, mismatched key, wrong `ath`/`htm`/`htu`, expired skew, replayed `jti` — with no detail about which check failed (anti-enumeration). The scheme-mismatch case above is the one failure that carries a `WWW-Authenticate: Bearer` challenge header — it tells the client which scheme to use, not which check failed. This also covers WebSocket: a bound token fails closed on the handshake (see [`websocket.md`](websocket.md) → App tokens on the handshake).

### `htu` is pinned to the configured origin

The server reconstructs `htu` exclusively from the configured public origin — `host` in `config.{env}.yml` (`FACET_HOST` in the release stack) — plus the request path, without query or fragment. It never consults `X-Forwarded-Proto` / `X-Forwarded-Host`: forwarded headers are attacker-controlled when a proxy is misconfigured, and trusting them would let an attacker pick an `htu` they hold a matching proof for.

The client rule: `htu` is the configured origin plus the request path. No query. No fragment. The server compares `htu` and ignores the query and fragment parts (RFC 9449 §4.3). The query string never enters the proof:

```http
GET /Api/crm/Company?per_page=1
→ proof htu: https://facet.example.tld/Api/crm/Company
```

Consequence for clients: **sign the configured origin, not the URL in the browser's address bar.** A proof whose `htu` differs in scheme, host, or port answers `400` at the token endpoint (and `401` at the API) with a message naming both URLs:

```
DPoP htu mismatch: expected https://facet.example.tld/OAuth/token, got http://facet.example.tld:8080/OAuth/token
```

Consequence for operators: a reverse proxy in front of Facet must either forward the public scheme and host unchanged, or `host` must be set to the exact public origin the clients see. A proxy that terminates TLS and forwards `http://backend:3000`-style internal origins breaks every DPoP client — set `host` (or `FACET_HOST`) to what the browser uses. The same configured origin is what discovery advertises as `issuer`.

### Claim contract

| Claim | Token endpoint | Refresh | API call | Violation |
| --- | --- | --- | --- | --- |
| `jti` | required, non-empty | required | required | grant → `400` (`invalid_claim`, or the replay code); API → `401` |
| `htm` | `POST` | `POST` | request method | mismatch → error |
| `htu` | token URL | token URL | request URL, no query or fragment | mismatch → error (names both URLs) |
| `iat` | required, inside the skew window | required | required | too old / too far future → error |
| `ath` | must be absent | must be absent | required, `base64url(SHA-256(access_token))` | wrong or unexpected `ath` → error |

Verification order: parse the JOSE header (reject private JWK members), verify the ES256 signature against the embedded public key, then the claims above, then the `(jkt, jti)` replay check. The proof key's thumbprint must equal the token's `cnf.jkt` (constant-time compare) before the replay check runs. On the token and refresh grants every failure is re-raised as that grant's own error type — `400` with the failure's error code (`invalid_dpop_proof`, `private_key_in_jwk`, `invalid_claim`, or `invalid_grant` on a replay); on the API surface every failure is the uniform `401`.

A working client lives at `e2e/fixtures/miniapp/index.html` — PKCE plus DPoP in vanilla JS, including the proof minting and the `DPoP` authorization scheme.

## Security properties

- **`redirect_uri` exact match, the loopback port wildcard, and no-path entries.** For an `app.App` entry, a registered entry whose port is `*` (http loopback hosts only — `localhost`, any `*.localhost` subdomain, `127.0.0.1`, `::1`, per RFC 8252 §7.3) matches any port on the same host and scheme; a registered path pins the presented path. A registered entry with no path matches any path on the same origin. Every other entry matches exactly. When `app_hosting.domains` is configured, an active app that is not `no_asset` also accepts the derived automatic origins with any path (`OAuth::Authorize.redirect_uris_for`); those entries are computed at request time, carry no path, and are not stored in the document. A mismatch at `/OAuth/authorize` is rendered as an error response (`InvalidRequest`), never as a redirect — an unvalidated redirect target is the classic code-theft vector. The same rule applies at `/OAuth/token`: the `redirect_uri` presented at token must equal the one bound to the code at authorize time. For the MCP branch, the registered list is the persisted `oauth_clients.redirect_uris` row for the presented `client_id`; matching is exact on scheme, host, port, and path (`RedirectUri.match_exact?`), with only the explicit `*` loopback-port exception. An empty or root registered path stays exact — `https://client.example/` does not accept `https://client.example/other-callback`. An unknown client or a redirect URI outside its list is refused at both consent and code issue. Entries are shape-validated at write time by the `app.App` Lua hook (`util.valid_redirect_uri`): `https` on any host, `http` on a loopback host only, and a `*` nowhere but the port of an http loopback entry. The http carve-out is the native-app loopback convention (RFC 8252): a local redirect needs no TLS setup, and http on loopback never leaves the machine — it is not accepted on any other host.
- **`code_challenge_method` is `S256` only.** `plain` is rejected at `parse_params`.
- **Single-use codes.** `CodeStore.consume` runs a Lua `HGETALL`+`DEL` atomically: two concurrent redemptions cannot both see the record. A second redemption returns `nil` and the token endpoint responds `invalid_grant`.
- **PKCE verification is constant-time.** The server recomputes `Base64URL(SHA-256(code_verifier))` (RFC 7636 §4.2) from the presented verifier and compares in constant time against the stored challenge.
- **DPoP proofs are single-use and key-bound.** A bound token carries `cnf.jkt`; the API requires the `DPoP` scheme plus a fresh proof whose key thumbprint matches, whose `jti` was never seen, and whose `ath` matches the presented token. Bearer presentation of a bound token fails closed, and so does DPoP presentation of an unbound token (B-338). See [DPoP sender-constrained tokens](#dpop-sender-constrained-tokens-rfc-9449).
- **Refresh tokens are client-bound.** An app refresh token names the `client_id` that exchanged the code; the refresh grant must present the same value. A wrong-client attempt answers `401 invalid_grant` and leaves the session intact — the check runs before reuse detection, so probing a stolen refresh token cannot revoke the rightful client's session. See [Client binding on app refresh tokens](#client-binding-on-app-refresh-tokens).
- **Password changes revoke app and MCP refresh sessions.** Both `OAuth::Refresh` paths compare the session's stored password version with the live password slot and revoke the session with `invalid_grant` when the password changed. The durable check covers a session that survived a Redis deletion failure.
- **Consent routes accept a human browser session only.** `GET`/`POST /OAuth/authorize` and the three `/OAuth/device/*` browser routes read the session themselves (`OAuth::Routes.current_account_id`) — they are public, so `AuthHandler` never runs its `typ`/`aud` filters on them. The helper accepts only a browser-session token: `typ: "access"` (or absent, the legacy default), no `aud`, and never `typ: "app"` or `typ: "preview"`. An app token is a machine credential minted for a third party; accepting one here would let any app the account authorized approve a device code — or an authorize request — as the account, electing any role it holds and escaping the app's own grant subset. An `aud`-bearing token is an MCP resource token, scoped to one role endpoint, and is refused for the same reason.
- **Device grant approvals are explicit, single-decision, and audited.** The device grant serves an allowlisted public client only; the user code is resolved through a non-disclosing 404 with a per-account and per-IP failure limit shared across lookup, approve, and deny; approve/deny/redeem are atomic and one-shot; the approval page names the requester. See [Device authorization grant (RFC 8628)](#device-authorization-grant-rfc-8628).
- **Re-validation at token time.** `Token.call` consumes the code, then re-reads the live account and role state, the `app.App` projection, and re-runs `GrantResolver.role_usable?` + `resolve`. An account disabled or missing, a role removed from the account, an app disabled, or a grant narrowed between authorize (≤60s earlier) and the token exchange yields `invalid_grant`. The MCP branch revalidates the same account-active and role-held rules and also requires the role's `connectivity` to include `mcp`. The brief's atomic-consume rule means this path still invalidates the code.
- **Delegated app tokens are not connectivity-gated.** The role `connectivity` field gates the programmatic channels (`mcp`, `webhook`, `api`, `assistant` — see [`iam.md`](iam.md) → Roles); the delegated app branch is browser-session-mediated and is never gated by it — `validate_election` checks account-held + live only, and the channel check lives in the MCP branch alone (`issue_mcp_code`, `Refresh.call_mcp`). The MCP-branch check is the shared `IAM::Helpers.mcp_channel?` derivation — the same helper the consent screen (`build_mcp_consent`) and the `/Api/_mcp/endpoints` directory run, so the consent gate, the code issuance, and the endpoint listing can never disagree on which roles can open MCP.
- **Fail-closed enforcement.** `AuthHandler.build_app_auth_context` returns `nil` (HTTP 401) when the app is missing/non-active, the role is missing, the role is not usable, or the effective scope is empty.
- **CORS by exact origin match, without credentials.** `OAuth::Cors` echoes the request `Origin` only when it appears in `app.App.allowed_origins` for at least one `active` app, or is a derived automatic origin of an active app that is not `no_asset` (from `app_hosting.domains`, resolved through `OAuth::OriginCache`). No `*` is used — browsers ignore `Access-Control-Allow-Origin: *` when `Authorization` is in `Access-Control-Allow-Headers`. The handler never sends `Access-Control-Allow-Credentials`: app-origin calls authenticate with a bearer or DPoP token, and the session cookie never travels cross-origin. Each stored `allowed_origins` entry is shape-validated and ownership-checked at create and every update by the `app.App` Lua hook (`util.valid_origin` and `util.origin_owned`): a bare origin (`scheme://host[:port]`) with no path, userinfo, query, fragment, or wildcard, `https` on any host, `http` on a loopback host only; its scheme, host, and port must match the app's custom `host`, a registered `redirect_uris` entry, or an automatic origin (`App::OriginPolicy.owned?`); a loopback origin is owned only when one of those rules is loopback. App-scoped callers cannot modify `allowed_origins`, `redirect_uris`, or `host`; `OAuth::OriginCache` and `OAuth::Authorize` re-apply the ownership predicate to stored entries and skip unowned rows.

## Consent screen always displayed

An account may hold multiple roles in Facet. An app login explicitly elects **one** role for the resulting session, so the consent screen is rendered every time the user reaches `/OAuth/authorize`. There is no "silent consent because you consented before" path and no consent store. The account's election is captured in the POST body and becomes the `role` claim of the issued app JWT.

## Origin cache invalidation

`OAuth::OriginCache` mirrors `Doctype::DefinitionStore` — `mark_stale` on every `app.App` mutation, lazy rebuild on the next read. The rebuild binds every owned stored `allowed_origins` entry (checked with `App::OriginPolicy.owned?` against the app's `host`, `redirect_uris`, `slug`, and `no_asset`) and every derived automatic origin of an active app that is not `no_asset` (from `app_hosting.domains`). An unowned stored origin is skipped, so a row that bypassed the authoring hook never enters the allowlist. An origin claimed by two different apps is dropped with one warning log line — fail closed. `Event::Subscriber::AppCache` is the Pub/Sub listener that calls `mark_stale` — it never rebuilds, only signals staleness. Started in `main.cr` before `HTTP::Server.routes` so any `app.App` mutation published after startup is observed. A fanout lost during a Redis outage is bounded by `cache.staleness_ttl_s` — reads past the bound rebuild without a fanout (see `doc/backend/replication.md` → `Event::Subscriber::DoctypeCache` → staleness bound).

`Websocket::Route` also consults the cache for the `/Ws` upgrade origin allowlist — the same registered set `OAuth::Cors` mirrors for `/Api/*` — so a deployed app's origin can open a WebSocket without backend config or restart (`doc/backend/websocket.md`).

## Internal apps, not adversarial

The brief scopes the App System to internal, bespoke frontends (sometimes agent-generated) for an organization using Facet as its data + identity source. The security posture reflects that: `redirect_uris` and grant content are trusted; PKCE-protected clients only (no `client_secret` — a `confidential` app signs in through the same flow; its app-owned API key is the backend credential); CORS allows the app's registered origins on the token endpoint and the API directly. When confidential clients with real client secrets arrive in a later phase, `client_secret_hash` lives in a side table — secret material must never enter an append-only log that cannot be erased.
