// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Thin client for the operator-managed service-account endpoints.
//
// Backend: `src/iam/routes.cr` —
//   POST   /Api/iam/service-accounts            create a service account ({id, name, roles, organizational_unit?})
//   GET    /Api/iam/accounts/:id/keys           list the account's keys (no secret)
//   POST   /Api/iam/accounts/:id/keys           create a key for the account
//   DELETE /Api/iam/accounts/:id/keys/:key_id   soft-revoke (idempotent)
//
// The raw key is returned exactly once, on create. Every write is
// CSRF-checked server-side, so the `X-Requested-With` header is sent here.

import { apiFetch } from '$lib/session.svelte';
import { apiErrorMessage } from '$lib/http.js';
import type { ApiKeyRecord, CreateApiKeyInput } from '$lib/iam/apiKeys.js';
import * as m from '$lib/paraglide/messages';

export interface CreateServiceAccountInput {
	/** Lowercase slug. The account email is `<id>@<configured domain>`. */
	id: string;
	name: string;
	/** Qualified `iam.Roles.{name}` ids. */
	roles: string[];
	/** Optional folder-like path. The server defaults to `/` and normalizes the boundaries. */
	organizational_unit?: string;
}

export interface CreatedServiceAccount {
	id: string;
	email: string;
	name: string;
	roles: string[];
	default_role: string;
	organizational_unit: string;
}

export interface CreatedAccountApiKey {
	id: string;
	/** The raw key (`fct_` + 26 chars) — shown once, never stored client-side. */
	key: string;
	display_prefix: string;
	expires_at: string | null;
	role_id: string;
}

type FetchFn = typeof fetch;

function accountKeysUrl(accountId: string): string {
	return `/Api/iam/accounts/${encodeURIComponent(accountId)}/keys`;
}

export async function createServiceAccount(
	input: CreateServiceAccountInput,
	fetchFn?: FetchFn
): Promise<CreatedServiceAccount> {
	const res = await apiFetch(
		'/Api/iam/service-accounts',
		{
			method: 'POST',
			headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
			body: JSON.stringify(input)
		},
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_service_account_create());
	return (await res.json()) as CreatedServiceAccount;
}

export async function listAccountApiKeys(
	accountId: string,
	fetchFn?: FetchFn
): Promise<ApiKeyRecord[]> {
	const res = await apiFetch(accountKeysUrl(accountId), {}, { fetch: fetchFn });
	if (!res.ok) throw await apiErrorMessage(res, m.errors_account_keys_load());
	return (await res.json()) as ApiKeyRecord[];
}

export async function createAccountApiKey(
	accountId: string,
	input: CreateApiKeyInput,
	fetchFn?: FetchFn
): Promise<CreatedAccountApiKey> {
	const res = await apiFetch(
		accountKeysUrl(accountId),
		{
			method: 'POST',
			headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
			body: JSON.stringify(input)
		},
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_account_key_create());
	return (await res.json()) as CreatedAccountApiKey;
}

export async function revokeAccountApiKey(
	accountId: string,
	keyId: string,
	fetchFn?: FetchFn
): Promise<boolean> {
	const res = await apiFetch(
		`${accountKeysUrl(accountId)}/${encodeURIComponent(keyId)}`,
		{
			method: 'DELETE',
			headers: { 'X-Requested-With': 'XMLHttpRequest' }
		},
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_account_key_revoke());
	return ((await res.json()) as { revoked: boolean }).revoked;
}
