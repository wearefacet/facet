// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Post-login return URL.
 *
 * The redirect to `/Login` carries the page the visitor wanted as a
 * `redirectTo` query param. The URL is the only carrier: the server hook has
 * no access to browser storage. `routes/Login/+page.svelte` reads the param
 * after a successful sign-in and navigates to the target; `hooks.server.ts`
 * reads it when a live session re-enters `/Login` (back button, session
 * restore, the client bounce of a failed post-login call) and returns the
 * visitor to the pending target instead of the workspace.
 *
 * Shared by `hooks.server.ts` (SSR loads) and `session.svelte.ts` (browser
 * `apiFetch`), so both sides send the same URL shape.
 */

/** Query-string key carrying the post-login return destination. */
export const REDIRECT_TO_PARAM = 'redirectTo';

/**
 * Whether `path` may be used as a post-login return target: relative,
 * same-origin (a leading `//` would be protocol-relative and off-site), and
 * not the login page itself (a `/Login` target would loop back into the
 * login flow).
 */
export function isSafeReturnTarget(path: string): boolean {
	return path.startsWith('/') && !path.startsWith('//') && !path.startsWith('/Login');
}

/**
 * Builds the `/Login` redirect URL with the requested path + query embedded
 * as the `redirectTo` param.
 *
 * Only relative, same-origin paths are valid targets; anything that fails
 * `isSafeReturnTarget` is dropped to `/`. Without this guard a bad target
 * could loop or send the user off-site after login.
 */
export function buildLoginRedirect(path: string): string {
	const target = isSafeReturnTarget(path) ? path : '/';
	return `/Login?${REDIRECT_TO_PARAM}=${encodeURIComponent(target)}`;
}

/**
 * Read side of the same contract: answers the post-login return target the
 * `redirectTo` query param carries, or `/` when the param is absent or fails
 * `isSafeReturnTarget`. The authenticated re-entry into `/Login` (the SSR
 * session guard) redirects there instead of dropping the target.
 */
export function safeRedirectTarget(params: URLSearchParams): string {
	const raw = params.get(REDIRECT_TO_PARAM);
	return raw !== null && isSafeReturnTarget(raw) ? raw : '/';
}
