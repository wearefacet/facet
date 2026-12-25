// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect, vi, afterEach } from 'vitest';
import { mfaSetup, switchActiveRole, verifyMfa } from './auth.svelte.js';
import { setExpiresAt } from './session.svelte.js';

/**
 * Unit tests for the frontend role-switch action.
 *
 * These run in Node (no `window`), which exercises the SSR branch of the role
 * store: `setRole` / `setPermissions` / `setScopes` are no-ops and
 * `invalidateAll()` is skipped (the success path gates it on
 * `typeof window !== 'undefined'`). The core contract asserted here is the
 * request itself — a role-bearing refresh POST — and the success/failure
 * return value. The fixture includes both `permissions` and `scopes` so a
 * future browser-environment test (or a refactor that drops the `window`
 * gate) would also exercise the scopes-forwarding branch.
 */

const REFRESH_URL = '/Api/iam/refresh';

function jsonResponse(body: unknown, status = 200): Response {
	return new Response(JSON.stringify(body), {
		status,
		headers: { 'Content-Type': 'application/json' }
	});
}

describe('switchActiveRole', () => {
	afterEach(() => {
		setExpiresAt(null);
	});

	it('POSTs a role-bearing refresh and returns true on success', async () => {
		const fetchFn = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
			const url = typeof input === 'string' ? input : input.toString();
			expect(url).toBe(REFRESH_URL);
			expect(init?.method).toBe('POST');
			const body = JSON.parse(String(init?.body));
			expect(body).toEqual({ cookie: true, role: 'iam.Roles.editor' });
			return jsonResponse({
				active_role: 'iam.Roles.editor',
				available_roles: ['iam.Roles.admin', 'iam.Roles.editor'],
				expires_at: Math.floor(Date.now() / 1000) + 900,
				permissions: { 'crm.Company': ['read', 'update'] },
				scopes: { 'crm.Company': { update: ['mine'] } }
			});
		});

		const ok = await switchActiveRole('iam.Roles.editor', fetchFn);
		expect(ok).toBe(true);
		expect(fetchFn).toHaveBeenCalledTimes(1);
	});

	it('returns false when the backend rejects the switch', async () => {
		const fetchFn = vi.fn(async () => jsonResponse({ error: 'Role not assigned' }, 403));
		const ok = await switchActiveRole('iam.Roles.editor', fetchFn);
		expect(ok).toBe(false);
	});
});

describe('MFA management confirmations', () => {
	afterEach(() => {
		vi.unstubAllGlobals();
	});

	it('mfaSetup sends the password confirmation with the account name', async () => {
		const fetchMock = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
			const url = typeof input === 'string' ? input : input.toString();
			expect(url).toBe('/Api/iam/mfa/totp/setup');
			expect(init?.method).toBe('POST');
			expect(JSON.parse(String(init?.body))).toEqual({
				password: 'current password',
				account: 'ada@example.tld'
			});
			return jsonResponse({ secret: 'JBSWY3DPEHPK3PXP', otpauth_uri: 'otpauth://totp/x' });
		});
		vi.stubGlobal('fetch', fetchMock);

		await expect(
			mfaSetup({ kind: 'password', value: 'current password' }, 'ada@example.tld')
		).resolves.toEqual({ secret: 'JBSWY3DPEHPK3PXP', otpauthUri: 'otpauth://totp/x' });
		expect(fetchMock).toHaveBeenCalledTimes(1);
	});

	it('mfaSetup sends an MFA-code confirmation as mfa_code', async () => {
		const fetchMock = vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
			expect(JSON.parse(String(init?.body))).toEqual({ mfa_code: '123456' });
			return jsonResponse({ secret: 'S', otpauth_uri: 'otpauth://totp/x' });
		});
		vi.stubGlobal('fetch', fetchMock);

		await mfaSetup({ kind: 'mfa_code', value: '123456' });
		expect(fetchMock).toHaveBeenCalledTimes(1);
	});

	it('verifyMfa sends the new enrollment code with the confirmation', async () => {
		const fetchMock = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
			const url = typeof input === 'string' ? input : input.toString();
			expect(url).toBe('/Api/iam/mfa/totp/verify');
			expect(init?.method).toBe('POST');
			expect(JSON.parse(String(init?.body))).toEqual({
				code: '654321',
				password: 'current password'
			});
			return jsonResponse({ ok: true, mfa_enabled: true, backup_codes: ['a1b2-c3d4'] });
		});
		vi.stubGlobal('fetch', fetchMock);

		await expect(
			verifyMfa('654321', { kind: 'password', value: 'current password' })
		).resolves.toEqual(['a1b2-c3d4']);
		expect(fetchMock).toHaveBeenCalledTimes(1);
	});

	it('mfaSetup omits the confirmation when the fresh session authorizes it', async () => {
		const fetchMock = vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
			expect(JSON.parse(String(init?.body))).toEqual({ account: 'ada@example.tld' });
			return jsonResponse({ secret: 'S', otpauth_uri: 'otpauth://totp/x' });
		});
		vi.stubGlobal('fetch', fetchMock);

		await mfaSetup(undefined, 'ada@example.tld');
		expect(fetchMock).toHaveBeenCalledTimes(1);
	});

	it('verifyMfa omits the confirmation when the fresh session authorizes it', async () => {
		const fetchMock = vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
			expect(JSON.parse(String(init?.body))).toEqual({ code: '654321' });
			return jsonResponse({ ok: true, mfa_enabled: true, backup_codes: ['a1b2-c3d4'] });
		});
		vi.stubGlobal('fetch', fetchMock);

		await expect(verifyMfa('654321')).resolves.toEqual(['a1b2-c3d4']);
		expect(fetchMock).toHaveBeenCalledTimes(1);
	});

	it('surfaces a 403 confirmation refusal', async () => {
		vi.stubGlobal(
			'fetch',
			vi.fn(async () => jsonResponse({ error: 'Recent confirmation is invalid' }, 403))
		);

		await expect(mfaSetup({ kind: 'password', value: 'wrong' }, 'ada@example.tld')).rejects.toThrow(
			'Recent confirmation is invalid'
		);
	});
});
