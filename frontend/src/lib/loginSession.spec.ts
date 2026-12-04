// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { loginSessionState, STALE_SESSION_THRESHOLD_S } from './auth.svelte';

/**
 * The login page must never honour a live session. The `/OAuth/authorize`
 * bounce sends an unauthenticated visitor to `/Login?redirectTo=…`; a
 * browser that still holds a session cookie would otherwise skip the
 * credential + MFA steps and return straight to the application.
 */
describe('loginSessionState', () => {
	const NOW = 1_900_000_000;

	it('treats a fresh page load (no tracked expiry) as an active session', () => {
		expect(loginSessionState(null, NOW)).toBe('active');
	});

	it('treats a token with more than the threshold left as active', () => {
		expect(loginSessionState(NOW + STALE_SESSION_THRESHOLD_S + 1, NOW)).toBe('active');
	});

	it('treats a token at the threshold edge as stale', () => {
		expect(loginSessionState(NOW + STALE_SESSION_THRESHOLD_S, NOW)).toBe('stale');
	});

	it('treats an expired token as stale', () => {
		expect(loginSessionState(NOW - 1, NOW)).toBe('stale');
	});

	it('honours a caller-provided threshold', () => {
		expect(loginSessionState(NOW + 60, NOW, 30)).toBe('active');
		expect(loginSessionState(NOW + 60, NOW, 90)).toBe('stale');
	});
});
