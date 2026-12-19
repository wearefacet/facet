# Security review — 2026-12-19

## Scope and method

- Review target: `c8ca95ea` and the current source worktree.
- Areas: backend, frontend, CLI, SDK, chat package, and deployment configuration.
- Method: static code review with small read-only parser checks.
- Limits: no exploit requests, no test suites, and no dependency CVE audit.
- No files were changed during the review. Existing worktree changes were left untouched.

## Critical findings

### 1. App-scoped credentials can mint unscoped API keys

**Evidence:** `src/iam/routes.cr:624-631`, `src/iam/routes.cr:1426-1432`, `src/iam/api_key.cr:199-219`, `src/http/auth_handler.cr:570-573`

The key-creation route requires only a real account ID. It accepts app-scoped tokens and app-owned API keys. The service checks whether the requested role is assigned to the account, but not whether the caller’s app grant allows that role.

The new key has no `app_id`. It therefore receives the full role instead of the app-grant intersection. An app can create a persistent key that escapes its grant. The list and revoke routes also use only the account ID.

**Fix:** Reject app-scoped callers on self-service key routes. Or bind each new key to the caller’s app, role, and effective grant. Require an explicit key-management permission.

### 2. Browser and MCP refresh sessions are interchangeable

**Evidence:** `src/oauth/token.cr:385-397`, `src/iam/redis_session.cr:106-122`, `src/iam/refresh.cr:67-74`, `src/iam/refresh.cr:97-137`, `src/oauth/routes.cr:472-503`

MCP and browser sessions use the same Redis session shape. Both have an empty `app` and `client_id`.

- IAM refresh rejects only sessions with a nonempty `app`.
- OAuth refresh treats every empty-`app` session as MCP.
- IAM refresh can change to another role assigned to the account.
- The resulting browser JWT has no MCP `aud` claim.

An MCP refresh token can therefore become a REST token, potentially with a more privileged assigned role. A browser refresh token can also enter the MCP refresh path without MCP consent.

**Fix:** Store an explicit session kind, audience, client binding, and role pinning. Reject session-kind mismatches in both refresh routes. Do not infer MCP from an empty `app` field.

### 3. Anonymous users bypass assistant conversation ownership

**Evidence:** `src/assistant/routes.cr:851-904`, `src/assistant/routes.cr:230-253`, `src/assistant/routes.cr:686-784`, `src/assistant/domain_builder/tools.cr:24-30`, `src/assistant/domain_builder/tools.cr:92-123`

`owning_caller_id` returns `nil` for anonymous callers. The ownership check and list scoping treat that as a bypass.

Without credentials, an attacker can:

- List conversations and obtain their IDs.
- Read conversation turns and message content.
- Inject turns or change conversation titles and archive state.
- Stream an existing domain-builder conversation while its draft exists.

Domain-builder tools run with system-tier RBAC bypass. Their main restriction is the draft-domain check, not the conversation owner.

**Fix:** Reject anonymous principals on every assistant route. Allow an ownership bypass only for the system principal. Recheck ownership and permissions at stream time. Apply an ownership check to cancellation too.

## High findings

### 4. Scoped credentials can replace MFA and obtain backup codes

**Evidence:** `src/iam/routes.cr:920-949`, `src/http/gates.cr:365-373`, `src/iam/mfa.cr:52-58`, `src/iam/mfa.cr:96-124`, `src/iam/backup_codes.cr:41-50`

App tokens and API keys pass the account gate. MFA setup overwrites the current secret. The caller can then verify its own TOTP value and receive a new set of backup codes. No recent password or current MFA confirmation is required.

**Fix:** Restrict MFA management to plain browser sessions. Require recent password or MFA confirmation. Keep the current enrollment active until the new one is verified.

### 5. Account disablement and recovery do not revoke access reliably

**Evidence:** `src/iam/refresh.cr:90-137`, `src/http/auth_handler.cr:579-586`, `src/http/auth_handler.cr:643-683`, `src/iam/password_reset.cr:128-176`

Browser refresh checks that the account exists but not that its status is active. A disabled or suspended account can keep rotating refresh tokens.

Password reset and change do not revoke existing sessions or API keys. Access-token authentication also does not reload account status or current role assignment.

**Fix:** Centralize live-principal validation. Check account status and role assignment during refresh. Revoke sessions and keys after password recovery, or use a credential version checked on every refresh and key use.

### 6. Bulk delete and cluster rollback authorize only the root

**Evidence:** `src/document/delete.cr:63-70`, `src/document/delete.cr:353-375`, `src/audit/rollback.cr:401-417`, `src/audit/rollback.cr:423-455`

Cascade delete checks the parent, then deletes every owned child through the raw mutation client. It does not check each child’s delete permission, row scope, or app grant.

Cluster rollback accepts update permission on the root as an alternative to permission on every affected document. It then restores or deletes the whole cluster.

**Fix:** Preflight every affected document with the correct action enforcer. Abort the complete operation on one denial.

### 7. A scoped wildcard read exposes the global audit log

**Evidence:** `src/rbac/validator.cr:822-825`, `src/audit/list.cr:764-770`, `src/audit/list.cr:173-190`

Validation allows named scopes on `*.*` permissions. Global audit rejects only `Denied`; it accepts `Scoped`. The query then reads mutations across all domains without applying a row scope.

A role with scoped wildcard read can therefore read audit metadata and visible values outside its intended rows.

**Fix:** Require `CanResult::All` for global audit. If scoped audit is required, apply the scope to every mutation’s target document.

### 8. Package upgrades check `create`, then update through the system actor

**Evidence:** `src/package/routes.cr:509-540`, `src/package/upgrade_job.cr:136-164`, `src/package/upgrade.cr:153-168`, `src/package/upgrade.cr:283-304`

Upgrade authorization requires `create` on domains, role templates, and apps. The job repeats those checks and calls `Upgrade.call` without the caller context. The upgrade writes as a system actor and updates existing role templates and other surfaces.

A caller with create permission but without update permission can change existing package surfaces.

**Fix:** Require `update` on every existing surface and `create` only for new surfaces. Pass the caller context into the upgrade and enforce role-authority ceilings.

### 9. App registration does not protect security-sensitive fields

**Evidence:** `data/seeds/app.App/script.lua:177-197`, `data/seeds/app.App/definition.yml:50-56`, `src/oauth/origin_cache.cr:102-138`, `src/oauth/cors.cr:68-105`

The app-scoped update guard blocks only grants and service identity fields. It still allows changes to `redirect_uris`, `allowed_origins`, `host`, and deployment pointers.

The origin hook checks only URL shape. It does not enforce the documented requirement that the origin belong to the app host. All active app origins enter a global credentialed-CORS allowlist.

This can expose authorization codes or permit API requests from a hostile registered origin. `SameSite=Lax` limits cross-site cookie attacks, but same-site hostile subdomains remain in scope.

**Fix:** Make security-sensitive app fields operator-only for app-scoped callers. Enforce origin ownership and avoid a global credentialed-CORS trust list.

### 10. Fresh domain publish does not require create permission

**Evidence:** `src/domain/routes.cr:207-217`, `src/domain/publish.cr:201-230`, `src/domain/copy.cr:110-123`

The route checks update permission on the draft. The fresh-target branch does not check create permission on `core.Domain`. `Copy.structure` then creates the live target through the raw mutation client.

**Fix:** Require `authorize_create` before every fresh-target publish. Keep the existing target-update check for overwrites.

### 11. Queued jobs continue after credential revocation

**Evidence:** `src/import_export/caller_context.cr:29-39`, `src/import_export/caller_context.cr:68-75`, `src/import_export/export_job.cr:74-79`, `src/import_export/import_job.cr:96-107`

Job context rebuilding does not check account status or current role assignment. The API-key path does not revalidate the key.

A job queued while authorized can still export data or write documents after the account is disabled, the role is removed, or the key is revoked.

**Fix:** Revalidate the account, role assignment, app grant, and API key when execution starts. Use one shared live-principal validator across jobs and capability consumption.

### 12. Upload limits run after unbounded disk spooling

**Evidence:** `src/artifact/routes.cr:102-111`, `src/artifact/routes.cr:128-149`, `src/artifact/uploader.cr:779-804`, `src/artifact/uploader.cr:908-919`, `src/artifact/multipart.cr:53-75`

Standalone upload is open to every authenticated account. The route copies the complete file to a tempfile before the uploader applies `max_upload_bytes`.

Multipart parsing also spools every file part without a cap and reads `$content` fully into memory.

**Fix:** Enforce request and per-part limits during the first read. Clean up all tempfiles on every error path. Add route-specific JSON body limits as well.

### 13. Windows device login passes a remote URL through `cmd.exe`

**Evidence:** `packages/cli/src/login.ts:285-290`, `packages/cli/src/login.ts:436-459`, `packages/cli/src/login.ts:640-643`

The CLI accepts `verification_uri_complete` as any nonempty server string. On Windows it passes that value to `cmd /c start`.

A malicious or compromised Facet instance can include shell metacharacters and run commands with the user’s privileges when device login opens the browser.

**Fix:** Do not pass remote URLs through `cmd /c`. Use a direct browser-launch API and allow only the expected HTTPS origin.

### 14. Webhook DNS validation can fail open to an unpinned dial

**Evidence:** `src/webhook/target_check.cr:85-94`, `src/webhook/target_check.cr:141-152`, `src/webhook/transport.cr:37-43`, `src/webhook/transport.cr:101-118`, `src/webhook/routes.cr:234-241`

A rejected or unresolved address returns `nil`. The transport interprets `nil` as a request to use the normal hostname dial. DNS can therefore answer public during validation and private during the later dial.

The webhook test route returns the receiver’s response body and headers, which can expose internal services. Exploitation requires webhook create or update permission; the seeded webhook channel is admin-only.

**Fix:** Distinguish “accepted address” from “rejected target.” Abort the dial on every rejection or resolution failure. Allow unpinned dials only for an explicit operator allowlist case.

## Medium and low findings

| Finding | Evidence and impact |
|---|---|
| **OIDC login CSRF** | `src/iam/oidc/routes.cr:55-70`, `src/iam/oidc/routes.cr:95-128`, `src/iam/oidc/state.cr:20-40`. State is not bound to the initiating browser. A victim can receive a session for the attacker’s account through a captured callback URL. Add a HttpOnly flow cookie bound to the state. |
| **OIDC discovery permits SSRF and credential forwarding** | `src/iam/oidc/discovery.cr:58-66`, `src/iam/oidc/discovery.cr:116-120`, `src/iam/oidc/discovery.cr:136-156`. Discovered token and JWKS URLs are fetched without destination checks. A malicious provider or provider administrator can reach internal services and receive client credentials. Require HTTPS and validate endpoints after DNS resolution. |
| **Search root resolution collides on document ID alone** | `src/search/query.cr:400-425`, `src/search/query.cr:432-434`, `src/document/sequence_id.cr:35-55`. Sequential IDs can repeat across doctypes. Recursive walk rows and terminal roots use only `hit_id`. Unrelated hits can share a root and bypass the intended root-read check. Key every step by `(domain, doc_type, id)`. |
| **Cache and ETag rules can preserve revoked access** | `src/document/routes.cr:280-290`, `src/document/routes.cr:346-358`, `src/http/caching.cr:70-71`, `src/http/caching.cr:108-129`, `src/http/caching.cr:144-152`. Collection `304` handling runs before list RBAC and accepts `If-None-Match: *`. Successful responses lack a private cache policy. Validators do not include effective permissions or app grants. Use `private, no-store`, or authorize before every `304` and version validators by effective authorization. |
| **Hidden fields can leak through labels and search** | `src/doctype/check.cr:282-307`, `src/document/read.cr:215-224`, `src/search/query.cr:287-294`. Content is masked, but `display_name` and the shared search corpus are not role-aware. A tagged field used in either template remains visible. The code emits only a warning. Reject tagged fields in shared templates or make labels and search role-aware. |
| **Export download checks only the account ID** | `src/import_export/routes.cr:583-606`, `src/import_export/routes.cr:718-735`, `src/domain/portable/routes.cr:626-631`. Another app, key, or role for the same account can download a job’s export if it knows the job ID. Current read permission is not rechecked. Bind downloads to full caller provenance and current authorization. |
| **Preview lists can cross draft boundaries** | `src/rbac/preview_enforcer.cr:138-143`, `src/document/list.cr:409-416`. View lists receive no preview-domain SQL restriction. A preview token for one draft can list view configuration from other drafts or live domains. Apply the parent-domain predicate to every listed row. |
| **Login return guard allows a backslash open redirect** | `frontend/src/lib/loginRedirect.ts:28-30`, `frontend/src/routes/Login/+page.svelte:162-172`, `frontend/src/hooks.server.ts:294-300`. A target such as `/\evil.example` passes the guard but is parsed as an off-site URL by browsers. Parse against a fixed origin and reject backslashes and control characters. |
| **Chat markdown emits unvalidated URLs** | `packages/chat/src/markdown/markdown-renderer.ts:252-261`, `packages/chat/src/markdown/Markdown.svelte:53-65`. Link and image schemes are not restricted before `{@html ...}` rendering. Active links require a click and a permissive host CSP. Remote images can disclose the viewer’s IP address. Reuse the scheme allowlist already present in the frontend renderer. |
| **CLI deploy follows symbolic links** | `packages/cli/src/deploy.ts:61-82`, `packages/cli/src/commands/deploy.ts:31-48`. A symlink in the build directory can upload a local file outside that directory. Reject symlinks and verify each real path remains inside the build root. |
| **MCP registration does not bind clients to redirect URIs** | `src/oauth/register.cr:63-74`, `src/oauth/authorize.cr:598-604`, `src/oauth/authorize.cr:646-667`. Registration is stateless, and authorization checks only URL shape. The attacker can control both the redirect URI and PKCE pair. Victim consent is required. Persist registrations and require an exact redirect-URI match. |
| **JSON and filter resource limits are incomplete** | `src/http/server.cr:109`, `src/document/list.cr:198`, `src/util/predicate_compiler.cr:1082-1141`. The global body cap is 200 MiB. JSON routes buffer and parse the full body. Container filters have no total element or bind cap. Large page arithmetic can also overflow. Add route-specific body, filter, bind, and pagination limits. |
| **Password-reset requests lack a throttling boundary** | `src/iam/routes.cr:1154-1184`, `src/iam/password_reset.cr:65-90`. Repeated public requests can send email and replace a live reset token. Add atomic per-account and per-IP cooldowns before token rotation or delivery. |

## Hardening concerns

- **Automatic assistant write tools:** `src/assistant/config.cr:84-149` enables automatic tool execution by default. Document content can reach the model, and write tools execute from model arguments. Require deterministic user approval with the exact tool name and arguments before every write.
- **Browser SDK refresh-token storage:** `packages/sdk/src/auth/storage.ts:39-64` stores a long-lived refresh token in script-readable `localStorage`. Prefer an HttpOnly cookie or memory-only/OS-protected storage.
- **Lua wall-clock limit:** `src/lua/engine.cr:197-261` notes that hooks do not run inside C calls. Pattern execution can exceed the intended deadline. Use a separate process with a hard CPU limit for untrusted scripts.
- **Registry metadata URLs:** `frontend/src/lib/packages/packagesClient.ts:714-726` and `frontend/src/lib/components/features/configure/PackageDetailView.svelte:491-503` accept repository URLs without scheme validation. Allow only HTTP(S). The current CSP reduces script-URL impact but does not remove phishing risk.
- **Development credentials:** Fixed keys and passwords in development and test configuration must never be reused in a deployed instance.

## Checks that did not reveal an issue

- JWT verification pins ES256 and validates signatures in `src/iam/jwt.cr:67-110`.
- No HTTP-reachable SQL injection was confirmed in the reviewed filter, sort, and aggregate paths. Values are bound, and identifiers and functions are restricted.
- No plaintext secret disclosure was confirmed in the reviewed secret-storage paths.
- No package-signature bypass or archive path traversal was confirmed in the reviewed package paths.

## Recommended order

1. Fix the three critical credential and anonymous-assistant issues first.
2. Centralize session-kind and live-principal validation across HTTP, refresh, jobs, and capabilities.
3. Add per-object authorization to every bulk operation.
4. Add regression specs for each finding before broader refactoring.
