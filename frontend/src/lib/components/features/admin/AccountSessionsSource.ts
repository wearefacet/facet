// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Thin client for the operator session-administration endpoints.
//
// Backend: `src/iam/routes.cr` —
//   GET    /Api/iam/accounts/:id/sessions              list the target's sessions
//   DELETE /Api/iam/accounts/:id/sessions/:session_id  revoke one
//   DELETE /Api/iam/accounts/:id/sessions              revoke every session
//
// Gated on `manage_sessions` on `iam.Account` plus the target-account
// authority ceiling. Both DELETEs are CSRF-checked server-side; `apiFetch`
// adds the `X-Requested-With` header to every mutating call. The list never
// carries refresh tokens — ids and metadata only.

import { apiFetch } from '$lib/session.svelte';
import { apiErrorMessage } from '$lib/http.js';
import type { AccountSession } from '../settings/SessionsSource.js';
import * as m from '$lib/paraglide/messages';

type FetchFn = typeof fetch;

export async function listAccountSessions(
	accountId: string,
	fetchFn?: FetchFn
): Promise<AccountSession[]> {
	const res = await apiFetch(
		`/Api/iam/accounts/${encodeURIComponent(accountId)}/sessions`,
		{},
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_sessions_load());
	const body = (await res.json()) as { sessions?: AccountSession[] };
	return body.sessions ?? [];
}

export async function revokeAccountSession(
	accountId: string,
	sessionId: string,
	fetchFn?: FetchFn
): Promise<void> {
	const res = await apiFetch(
		`/Api/iam/accounts/${encodeURIComponent(accountId)}/sessions/${encodeURIComponent(sessionId)}`,
		{ method: 'DELETE' },
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_session_revoke());
}

/**
 * Revokes every session of the target account and returns the count the
 * backend reports. When the target is the caller's own account, the backend
 * keeps the session serving the request alive.
 */
export async function revokeAccountSessions(accountId: string, fetchFn?: FetchFn): Promise<number> {
	const res = await apiFetch(
		`/Api/iam/accounts/${encodeURIComponent(accountId)}/sessions`,
		{ method: 'DELETE' },
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_sessions_revoke_all());
	const body = (await res.json()) as { revoked?: number };
	return body.revoked ?? 0;
}
