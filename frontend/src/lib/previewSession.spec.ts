// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect, afterEach, vi, beforeEach } from 'vitest';
import {
	getPreviewSession,
	isPreviewActive,
	setPreviewSession,
	clearPreviewSession,
	expirePreviewSession,
	consumeLastPreviewEnd,
	getLastPreviewEnd,
	previewAppliesToPath,
	withPreviewBearer,
	renewPreviewSession,
	builderPreviewActive,
	previewExpired,
	RENEW_AHEAD_S,
	type PreviewSession
} from './previewSession.svelte';
import { doctypeRegistryCache, domainListCache } from './datasource/clientCache.js';

/**
 * Unit tests for the preview-session store's pure helpers and the store's
 * SSR contract. These run in Node (no `window`), where the module-level
 * hydration block is skipped, the storage/cookie writes are no-ops and
 * `setPreviewSession` is a **no-op on the store**: module `$state` compiles
 * to plain shared state on the server, so a write there would leak one
 * user's preview token into concurrent SSR requests.
 */

const SESSION: PreviewSession = {
	draftId: '_abc',
	token: 'test-token',
	expiresAt: Math.floor(Date.now() / 1000) + 60
};

vi.mock('./session.svelte.js', () => ({ apiFetch: vi.fn() }));

import { apiFetch } from './session.svelte.js';
const apiFetchMock = vi.mocked(apiFetch);

describe('builderPreviewActive', () => {
	it('matches the builder preview entry route', () => {
		expect(builderPreviewActive('/Builder/_abc/preview')).toBe(true);
		expect(builderPreviewActive('/Builder/_abc/preview/')).toBe(true);
		expect(builderPreviewActive('/Builder/_abc/preview/crm/Company')).toBe(true);
	});

	it('does not match build-mode tabs', () => {
		expect(builderPreviewActive('/Builder/_abc/overview')).toBe(false);
		expect(builderPreviewActive('/Builder/_abc/doctypes')).toBe(false);
		expect(builderPreviewActive('/Builder/_abc')).toBe(false);
		expect(builderPreviewActive('/Builder')).toBe(false);
	});

	it('does not match a segment that merely starts with "preview"', () => {
		expect(builderPreviewActive('/Builder/_abc/previewx')).toBe(false);
	});

	it('does not match live routes', () => {
		expect(builderPreviewActive('/_abc')).toBe(false);
		expect(builderPreviewActive('/Settings')).toBe(false);
	});
});

describe('previewExpired', () => {
	it('is not expired inside the bound draft live URL', () => {
		expect(previewExpired(SESSION, '/_abc')).toBe(false);
		expect(previewExpired(SESSION, '/_abc/Widget/01JX')).toBe(false);
	});

	it('is not expired while the entry redirect is in flight', () => {
		expect(previewExpired(SESSION, '/Builder/_abc/preview')).toBe(false);
		expect(previewExpired(SESSION, '/Builder/_abc/preview/crm/Company')).toBe(false);
	});

	it('expires once the user leaves the draft and the entry route', () => {
		expect(previewExpired(SESSION, '/Settings')).toBe(true);
		expect(previewExpired(SESSION, '/crm/Company')).toBe(true);
		// Another draft's builder routes are outside the bound draft too.
		expect(previewExpired(SESSION, '/Builder/_xyz/overview')).toBe(true);
		expect(previewExpired(SESSION, '/Builder')).toBe(true);
	});

	it('scopes the live-URL check to the exact draft id', () => {
		// A live domain whose id merely starts with the draft id must not
		// count as the draft's URL.
		expect(previewExpired(SESSION, '/_abcd')).toBe(true);
	});
});

describe('previewAppliesToPath', () => {
	it('applies to document-API paths', () => {
		expect(previewAppliesToPath('/Api/crm/Deal')).toBe(true);
		expect(previewAppliesToPath('/Api/core/DocType')).toBe(true);
		expect(previewAppliesToPath('/Api/_abc/Widget')).toBe(true);
	});

	it('strips the query string before matching', () => {
		expect(previewAppliesToPath('/Api/crm/Deal?since=42')).toBe(true);
		expect(previewAppliesToPath('/Api/iam/me?x=1')).toBe(false);
	});

	it('never applies outside the API namespaces', () => {
		expect(previewAppliesToPath('/Login')).toBe(false);
		expect(previewAppliesToPath('/_abc')).toBe(false);
		expect(previewAppliesToPath('/OAuth/authorize')).toBe(false);
	});

	it('excludes the identity endpoints the backend refuses for preview', () => {
		expect(previewAppliesToPath('/Api/iam/me')).toBe(false);
		expect(previewAppliesToPath('/Api/iam/refresh')).toBe(false);
		expect(previewAppliesToPath('/Api/iam')).toBe(false);
		// A domain whose id merely starts with "iam" is still document API.
		expect(previewAppliesToPath('/Api/iamx/Thing')).toBe(true);
	});

	it('excludes settings and notifications', () => {
		expect(previewAppliesToPath('/Api/settings')).toBe(false);
		expect(previewAppliesToPath('/Api/settings/locale')).toBe(false);
		expect(previewAppliesToPath('/Api/notifications')).toBe(false);
		expect(previewAppliesToPath('/Api/notifications/unread')).toBe(false);
	});

	it('excludes the issuance route so re-issue rides the real cookie session', () => {
		expect(previewAppliesToPath('/Api/core/Domain/_abc/preview-session')).toBe(false);
		expect(previewAppliesToPath('/Api/core/Domain/_xyz/preview-session')).toBe(false);
		// Neighbouring routes stay overlaid.
		expect(previewAppliesToPath('/Api/core/Domain/_abc/publish')).toBe(true);
	});
});

describe('withPreviewBearer', () => {
	it('injects the Bearer header on a GET and keeps the request shape', async () => {
		const request = new Request('http://backend/Api/crm/Deal');
		const outbound = await withPreviewBearer(request, 'tok-1');
		expect(outbound.headers.get('Authorization')).toBe('Bearer tok-1');
		expect(outbound.method).toBe('GET');
		expect(outbound.url).toBe('http://backend/Api/crm/Deal');
	});

	it('replaces an existing Authorization header', async () => {
		const request = new Request('http://backend/Api/crm/Deal', {
			headers: { Authorization: 'Bearer old' }
		});
		const outbound = await withPreviewBearer(request, 'tok-2');
		expect(outbound.headers.get('Authorization')).toBe('Bearer tok-2');
	});

	it('buffers and preserves a POST body', async () => {
		const request = new Request('http://backend/Api/crm/Deal', {
			method: 'POST',
			headers: { 'Content-Type': 'application/json' },
			body: '{"name":"x"}'
		});
		const outbound = await withPreviewBearer(request, 'tok-3');
		expect(outbound.headers.get('Authorization')).toBe('Bearer tok-3');
		expect(outbound.method).toBe('POST');
		expect(await outbound.text()).toBe('{"name":"x"}');
	});
});

describe('store (SSR contract)', () => {
	afterEach(() => clearPreviewSession());

	it('setPreviewSession is a no-op on the store in Node (server safety)', () => {
		// The whole preview-bounce bug: a server-side write poisons the shared
		// module state. In Node (no `window`) the write must be dropped.
		setPreviewSession(SESSION);
		expect(getPreviewSession()).toBeNull();
		expect(isPreviewActive()).toBe(false);
	});

	it('clearPreviewSession keeps the store empty and never throws', () => {
		clearPreviewSession();
		expect(getPreviewSession()).toBeNull();
		expect(isPreviewActive()).toBe(false);
	});

	it('drops the principal-scoped definition caches on set and on clear', () => {
		// While the overlay is active the cached `core.DocType` / `core.Domain`
		// snapshots are draft-scoped, so both stores drop when the overlay
		// engages and when it clears — otherwise a stale principal-scoped
		// snapshot survives the switch for up to the 60s TTL. The drops run
		// before the browser guard, so they fire on the server too (no-ops
		// there, observable here).
		const registrySpy = vi.spyOn(doctypeRegistryCache, 'invalidate');
		const domainListSpy = vi.spyOn(domainListCache, 'invalidate');

		setPreviewSession(SESSION);
		expect(registrySpy).toHaveBeenCalled();
		expect(domainListSpy).toHaveBeenCalled();

		registrySpy.mockClear();
		domainListSpy.mockClear();

		clearPreviewSession();
		expect(registrySpy).toHaveBeenCalled();
		expect(domainListSpy).toHaveBeenCalled();
	});
});

describe('death notice', () => {
	beforeEach(() => {
		clearPreviewSession();
		consumeLastPreviewEnd();
	});
	afterEach(() => clearPreviewSession());

	it('expirePreviewSession records the notice; clearPreviewSession does not', () => {
		clearPreviewSession();
		expect(getLastPreviewEnd()).toBeNull();
		expirePreviewSession('_abc');
		expect(getLastPreviewEnd()).toEqual({ draftId: '_abc', reason: 'expired' });
	});

	it('consume reads once and clears', () => {
		expirePreviewSession('_abc');
		expect(consumeLastPreviewEnd()).toEqual({ draftId: '_abc', reason: 'expired' });
		expect(consumeLastPreviewEnd()).toBeNull();
	});

	it('expirePreviewSession tears the store down with the notice set', () => {
		expirePreviewSession('_abc');
		expect(getPreviewSession()).toBeNull();
		expect(isPreviewActive()).toBe(false);
	});
});

describe('renewPreviewSession', () => {
	beforeEach(() => {
		apiFetchMock.mockReset();
		clearPreviewSession();
	});
	afterEach(() => clearPreviewSession());

	it('re-issues through the real cookie session and parses the payload', async () => {
		apiFetchMock.mockResolvedValueOnce(
			Response.json(
				{ data: { token: 'tok-2', preview_domain: '_abc', expires_at: 999_999 } },
				{ status: 201 }
			)
		);

		await renewPreviewSession(SESSION);

		expect(apiFetchMock).toHaveBeenCalledOnce();
		const [input, init] = apiFetchMock.mock.calls[0];
		expect(input).toBe('/Api/core/Domain/_abc/preview-session');
		expect(init?.method).toBe('POST');
		expect(init?.body).toBe('{}');
	});

	it('stays silent when the re-issue fails', async () => {
		apiFetchMock.mockResolvedValueOnce(new Response(null, { status: 401 }));
		await expect(renewPreviewSession(SESSION)).resolves.toBeUndefined();
		expect(apiFetchMock).toHaveBeenCalledOnce();
	});

	it('stays silent when the request throws', async () => {
		apiFetchMock.mockRejectedValueOnce(new Error('network down'));
		await expect(renewPreviewSession(SESSION)).resolves.toBeUndefined();
	});

	it('does nothing without a session', async () => {
		await renewPreviewSession();
		expect(apiFetchMock).not.toHaveBeenCalled();
	});

	it('keeps the renew window ahead of expiry', () => {
		// The re-issue must fire before the token dies — the window is part of
		// the contract the layout's death notice leans on.
		expect(RENEW_AHEAD_S).toBeGreaterThan(0);
		expect(RENEW_AHEAD_S).toBeLessThan(3600);
	});
});
