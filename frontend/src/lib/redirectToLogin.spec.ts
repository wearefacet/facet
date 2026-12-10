// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect, afterEach, vi } from 'vitest';
import { redirectToLogin } from './session.svelte.js';

/**
 * `redirectToLogin` writes `window.location.href` directly. The node
 * environment has no `window`, so each test stubs a minimal one and asserts
 * on the captured `href` writes. The `/Login` no-op is the LDR-02 guard: a
 * 401 while already on the login page must not reload it — rebuilding the
 * login URL from the login path itself always drops the pending `redirectTo`
 * target (`buildLoginRedirect` refuses a `/Login` destination), so the
 * navigation would strand the visitor on `/Login?redirectTo=/`.
 */

interface FakeLocation {
	pathname: string;
	search: string;
	href: string;
}

function stubWindow(pathname: string, search: string = ''): FakeLocation {
	const location: FakeLocation = { pathname, search, href: '' };
	vi.stubGlobal('window', { location });
	return location;
}

afterEach(() => {
	vi.unstubAllGlobals();
});

describe('redirectToLogin', () => {
	it('navigates to /Login with the current path + query as the return target', () => {
		const location = stubWindow('/hr/Employee', '?page=2');
		redirectToLogin();
		expect(location.href).toBe('/Login?redirectTo=%2Fhr%2FEmployee%3Fpage%3D2');
	});

	it('is a no-op when the browser is already on /Login', () => {
		const location = stubWindow('/Login', '?redirectTo=%2FOAuth%2Fauthorize');
		redirectToLogin();
		expect(location.href).toBe('');
	});
});
