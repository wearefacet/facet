// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Preview-session state bridge.
 *
 * The Builder "Preview" toggle issues a short-lived capability token scoped
 * to a draft domain. While a preview session is active, document-API requests
 * carry `Authorization: Bearer <token>`, and the backend's
 * `RBAC::PreviewEnforcer` authorises operations purely on draft-domain
 * identity.
 *
 * The overlay is **scoped**: `previewAppliesToPath` excludes the endpoints
 * the preview principal cannot call (identity, settings, notifications) and
 * the issuance route itself. Client-side that gate lives in `apiFetch`;
 * server-side (full page loads) `hooks.server.ts` applies the same predicate
 * before injecting the Bearer header.
 *
 * The token lives in **two** client-side stores:
 *
 *   1. `sessionStorage` (under `facet.preview-session`) — read by the in-memory
 *      reactive store on hydration so a same-tab client-side navigation
 *      preserves the preview principal across SvelteKit route loads.
 *   2. A JS-readable cookie `facet.preview-session` — read by
 *      `hooks.server.ts` on a **full reload (F5)** of a live URL during
 *      preview. The hook forwards it to `event.locals.previewSession`, and
 *      `handleFetch` overlays the Bearer header on document-API fetches. The
 *      AuthHandler holds a precedence rule that lets a `typ: "preview"`
 *      Bearer header win over the `auth_token` cookie (so the draft reads are
 *      authorised even though the cookie session still travels with the
 *      request via SvelteKit's `event.fetch` cookie forwarding).
 *
 * The cookie is intentionally **not** HttpOnly: JavaScript writes and clears
 * it (the token travels in the JWT bearer header over TLS, and the cookie
 * carries the same payload as `sessionStorage`). The cookie is scoped to the
 * whole origin and expires when the token does — Safari's "less than 24h"
 * cookie clamp does not apply because the value is short and the path is
 * first-party.
 *
 * The in-memory store is **browser-only** (`setPreviewSession` is a no-op on
 * the server): server-side `$state` compiles to plain module state shared by
 * every concurrent SSR request, so a server-side write would leak one user's
 * preview token into unrelated requests. SSR instead reads the request-scoped
 * cookie through the hook.
 *
 * The token is **re-issued before expiry** (`RENEW_AHEAD_S`): a timer set
 * alongside the store fires shortly before `expiresAt` and swaps in a fresh
 * token, so an hour-long review session (`iam.jwt.preview_token_ttl`) does
 * not die under the user.
 *
 * Mirrors the module-level-$state pattern of `navState.svelte.ts`,
 * `permissions.svelte.ts`, `theme.svelte.ts` — no `setContext`.
 */

import { doctypeRegistryCache, domainListCache } from './datasource/clientCache.js';

const STORAGE_KEY = 'facet.preview-session';
const COOKIE_KEY = 'facet.preview-session';

export interface PreviewSession {
	/** Draft domain id (`_abc`-style) the token is scoped to. */
	draftId: string;
	/** Short-lived JWT issued by `POST /Api/core/Domain/:id/preview-session`. */
	token: string;
	/** Unix seconds; the backend's `iam.jwt.preview_token_ttl` (1h by default). */
	expiresAt: number;
}

let session = $state<PreviewSession | null>(null);

/** Death notice consumed by the root layout — one toast per dead preview. */
let lastEnd = $state<{ draftId: string; reason: 'expired' } | null>(null);

/**
 * Drops the singleton definition caches alongside the auth-surface switch.
 *
 * While a preview session is active, every document-API call carries the
 * preview Bearer, so `core.DocType` / `core.Domain` list responses are scoped
 * to the bound draft (`PreviewEnforcer.list_where_clauses`). Cached snapshots
 * are therefore principal-scoped, not just time-scoped: they must drop when
 * the overlay engages (the pre-preview snapshots understate the draft) and
 * when it clears (the preview-scoped snapshots would understate the live
 * domains for up to the 60s TTL). No-op on the server — the caches are
 * browser-only.
 */
function invalidatePrincipalScopedCaches(): void {
	doctypeRegistryCache.invalidate();
	domainListCache.invalidate();
}

// ── Pure URL predicates ─────────────────────────────────────────────────

/**
 * True when the preview Bearer overlay applies to this request path.
 *
 * Denylist on purpose: document-API paths default to riding the preview
 * principal (cross-domain reference reads must reach `PreviewEnforcer`, which
 * denies what the draft does not grant). Excluded:
 *
 * - non-`/Api/` paths — nothing to authorise;
 * - `/Api/iam/*` — identity endpoints refuse preview principals by design
 *   (`AuthHandler.verified_account_id` ignores preview contexts), so overlay
 *   them and every one 401s;
 * - `/Api/settings/*`, `/Api/notifications/*` — same refusal; the overlays
 *   previously rode along and turned routine polls into preview-killers;
 * - `POST /Api/core/Domain/:id/preview-session` — issuance (and re-issue)
 *   must always ride the real cookie session: the capability is minted
 *   against the caller's real identity.
 *
 * Shared by `apiFetch` (client) and `hooks.server.ts` (SSR) so both layers
 * agree on where the preview token may speak.
 */
const PREVIEW_SESSION_ISSUANCE_RE = /^\/Api\/core\/Domain\/[^/]+\/preview-session$/;

export function previewAppliesToPath(input: string): boolean {
	const path = input.split('?')[0];
	if (!path.startsWith('/Api/')) return false;
	if (path === '/Api/iam' || path.startsWith('/Api/iam/')) return false;
	if (path === '/Api/settings' || path.startsWith('/Api/settings/')) return false;
	if (path === '/Api/notifications' || path.startsWith('/Api/notifications/')) return false;
	if (PREVIEW_SESSION_ISSUANCE_RE.test(path)) return false;
	return true;
}

/**
 * Returns a copy of `request` carrying the preview Bearer header. Buffered
 * for non-GET/HEAD methods — passing the original Request's stream body
 * straight into a new Request throws in Node ("duplex option is required
 * when sending a body").
 */
export async function withPreviewBearer(request: Request, token: string): Promise<Request> {
	const headers = new Headers(request.headers);
	headers.set('Authorization', `Bearer ${token}`);
	const body =
		request.method === 'GET' || request.method === 'HEAD'
			? undefined
			: await request.arrayBuffer();
	return new Request(request.url, {
		method: request.method,
		headers,
		redirect: request.redirect,
		referrer: request.referrer,
		mode: request.mode,
		credentials: request.credentials,
		body
	});
}

/**
 * True while the current URL is a builder preview route
 * (`/Builder/{draft}/preview...`) — the URL-derived half of the Build/Preview
 * segmented toggle. Independent of the token store: the toggle shows preview
 * state as soon as the entry route mounts, before the token lands.
 */
export function builderPreviewActive(pathname: string): boolean {
	return /\/Builder\/[^/]+\/(preview)(\/|$)/.test(pathname);
}

/**
 * True when the active preview session's bound draft no longer matches the
 * current URL — the user has left both the draft's live URL and the entry
 * redirect, so the session must be cleared.
 *
 * Valid while in the live URL of the bound draft (`/{draftId}`,
 * `/{draftId}/Widget/...`) OR while the brief redirect through
 * `/Builder/{draftId}/preview/...` is in flight (the redirect page issues
 * the token then navigates to the live URL — clearing during it would cancel
 * the preview before it started). The `/Builder/{draftId}/preview/*` path is
 * the entry point; the preview is fully active once the user lands on
 * `/{draftId}`.
 */
export function previewExpired(session: PreviewSession, pathname: string): boolean {
	const inLive = pathname === `/${session.draftId}` || pathname.startsWith(`/${session.draftId}/`);
	const inEntry = pathname.startsWith(`/Builder/${session.draftId}/preview`);
	return !inLive && !inEntry;
}

// ── Store mutation ───────────────────────────────────────────────────────

export function getPreviewSession(): PreviewSession | null {
	return session;
}

export function isPreviewActive(): boolean {
	return session !== null;
}

export function setPreviewSession(next: PreviewSession): void {
	// Cache drops run first and unguarded — they are no-ops on the server and
	// must fire on every auth-surface switch in the browser.
	invalidatePrincipalScopedCaches();
	// Browser-only store write. On the server `$state` compiles to plain
	// module state shared by every concurrent SSR request; a write here would
	// leak one user's preview token into unrelated requests (and a leaked
	// overlay on `/Api/iam/me` 401s the whole app to /Login). SSR overlays
	// the Bearer in `handleFetch` from the request-scoped cookie instead.
	if (typeof window === 'undefined') return;
	session = next;
	try {
		window.sessionStorage.setItem(STORAGE_KEY, JSON.stringify(next));
	} catch {
		/* storage disabled (private mode) — swallow */
	}
	writePreviewCookie(next);
	scheduleRenewal(next);
}

/**
 * Ends the preview session deliberately — the Exit-preview action, logout,
 * or the layout's URL-expiry effect. Records no death notice: the user
 * chose (or caused) the exit, so there is nothing to announce.
 */
export function clearPreviewSession(): void {
	session = null;
	stopRenewal();
	invalidatePrincipalScopedCaches();
	if (typeof window !== 'undefined') {
		try {
			window.sessionStorage.removeItem(STORAGE_KEY);
		} catch {
			/* storage disabled (private mode) — swallow */
		}
		clearPreviewCookie();
	}
}

/**
 * The preview token died under the user — an API 401 on a document call (TTL
 * elapsed, draft published or dropped). Records the death notice the root
 * layout turns into a toast + return to the Builder, then tears the session
 * down. Callers pass the draft id from the very session that got the 401, so
 * the notice survives even if a concurrent 401 cleared the store first.
 */
export function expirePreviewSession(draftId: string): void {
	lastEnd = { draftId, reason: 'expired' };
	clearPreviewSession();
}

/** Reads the pending death notice, if any. */
export function getLastPreviewEnd(): { draftId: string; reason: 'expired' } | null {
	return lastEnd;
}

/** Reads and clears the death notice — the layout surfaces it exactly once. */
export function consumeLastPreviewEnd(): { draftId: string; reason: 'expired' } | null {
	const ended = lastEnd;
	lastEnd = null;
	return ended;
}

// ── Renewal (re-issue before expiry) ────────────────────────────────────

/** How long before `expiresAt` the re-issue fires (seconds). */
export const RENEW_AHEAD_S = 120;

let renewalTimer: ReturnType<typeof setTimeout> | null = null;

/**
 * Arms the re-issue timer for `next`. Called from `setPreviewSession`'s
 * browser branch only — a timer scheduled on the server would be shared
 * module state and never fires in a request-scoped world anyway.
 * A token already inside the renew window re-issues immediately.
 */
function scheduleRenewal(next: PreviewSession): void {
	stopRenewal();
	const nowS = Math.floor(Date.now() / 1000);
	const delayMs = Math.max(0, (next.expiresAt - RENEW_AHEAD_S - nowS) * 1000);
	renewalTimer = setTimeout(() => {
		renewalTimer = null;
		void renewPreviewSession();
	}, delayMs);
}

function stopRenewal(): void {
	if (renewalTimer !== null) {
		clearTimeout(renewalTimer);
		renewalTimer = null;
	}
}

/**
 * Re-issues the preview capability token and swaps it into the store.
 *
 * The POST rides the **real cookie session** — the issuance route is excluded
 * from the overlay (`previewAppliesToPath`). Failure stays silent: the store
 * keeps the old token, and when it truly expires the next document-API 401
 * clears the session and surfaces the death through the layout notice.
 * `current` exists for tests; production callers read the store.
 */
export async function renewPreviewSession(current?: PreviewSession): Promise<void> {
	const active = current ?? getPreviewSession();
	if (!active) return;
	try {
		const { apiFetch } = await import('./session.svelte.js');
		const res = await apiFetch(`/Api/core/Domain/${active.draftId}/preview-session`, {
			method: 'POST',
			headers: { 'Content-Type': 'application/json' },
			body: '{}'
		});
		if (!res.ok) return;
		const body = (await res.json()) as {
			data: { token: string; preview_domain: string; expires_at: number };
		};
		// Guard swap: the user may have exited (or switched drafts) while the
		// request was in flight — only refresh the same draft's preview.
		if (getPreviewSession()?.draftId !== active.draftId) return;
		setPreviewSession({
			draftId: body.data.preview_domain,
			token: body.data.token,
			expiresAt: body.data.expires_at
		});
	} catch {
		/* network failure — silent; the next 401 clears + surfaces */
	}
}

// ── Hydration ────────────────────────────────────────────────────────────

/** Reads the preview cookie off `document.cookie`, fresh-checking the payload. */
function readPreviewCookie(): PreviewSession | null {
	if (typeof document === 'undefined') return null;
	const prefix = `${COOKIE_KEY}=`;
	const raw = document.cookie
		.split('; ')
		.find((c) => c.startsWith(prefix))
		?.slice(prefix.length);
	if (!raw) return null;
	try {
		const parsed = JSON.parse(decodeURIComponent(raw)) as PreviewSession;
		if (parsed.expiresAt > Math.floor(Date.now() / 1000)) return parsed;
	} catch {
		/* malformed cookie — treated as absent */
	}
	return null;
}

// On first client access, hydrate from sessionStorage so a reload of an
// in-preview URL keeps the preview principal. SSR runs with `session = null`.
if (typeof window !== 'undefined') {
	let restored: PreviewSession | null = null;
	const stored = window.sessionStorage.getItem(STORAGE_KEY);
	if (stored) {
		try {
			const parsed = JSON.parse(stored) as PreviewSession;
			// Drop expired tokens at hydration so a stale value from a long-ago
			// tab does not poison the first request — the backend would 401
			// and we'd silently fall back, but explicit drop is less noisy.
			if (parsed.expiresAt > Math.floor(Date.now() / 1000)) {
				restored = parsed;
			} else {
				window.sessionStorage.removeItem(STORAGE_KEY);
				clearPreviewCookie();
			}
		} catch {
			window.sessionStorage.removeItem(STORAGE_KEY);
			clearPreviewCookie();
		}
	}
	// Cookie fallback: cookies are shared across tabs, sessionStorage is not.
	// Without this, opening an in-preview URL in a second tab loses the
	// preview principal even though the cookie still carries it for SSR.
	if (!restored) restored = readPreviewCookie();
	if (restored) {
		session = restored;
		try {
			window.sessionStorage.setItem(STORAGE_KEY, JSON.stringify(restored));
		} catch {
			/* storage disabled — swallow */
		}
		scheduleRenewal(restored);
	}
}

/**
 * Writes the preview session as a JS-readable cookie. Read by
 * `hooks.server.ts` on a full reload so SSR fetches can overlay the Bearer
 * token before any draft-domain request leaves the server. The cookie's
 * `max-age` mirrors the token TTL so an expired token disappears on its own.
 */
function writePreviewCookie(next: PreviewSession): void {
	if (typeof document === 'undefined') return;
	const maxAge = Math.max(0, next.expiresAt - Math.floor(Date.now() / 1000));
	const value = encodeURIComponent(JSON.stringify(next));
	// `sameSite=Lax` so the cookie travels on same-origin navigations (incl.
	// full reloads) but is not attached to cross-site requests. `secure` is
	// omitted to keep local `http://localhost` dev working; production sits
	// behind TLS where the bearer header (not the cookie) is the auth source.
	document.cookie = `${COOKIE_KEY}=${value}; Max-Age=${maxAge}; Path=/; SameSite=Lax`;
}

function clearPreviewCookie(): void {
	if (typeof document === 'undefined') return;
	document.cookie = `${COOKIE_KEY}=; Max-Age=0; Path=/; SameSite=Lax`;
}
