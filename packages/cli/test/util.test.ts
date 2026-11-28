// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { generateSecret } from '../src/util.js';

describe('generateSecret', () => {
	it('produces a URL-safe password that parses as DATABASE_URL userinfo', () => {
		// Plain base64 emits `/` and `+`; `/` closes the URI authority and the
		// backend then fails with "Invalid URI: bad port".
		for (let i = 0; i < 64; i++) {
			const password = generateSecret();
			expect(password).toMatch(/^[A-Za-z0-9_-]+$/);
			const url = new URL(`postgres://facet:${password}@postgres:5432/facet`);
			expect(url.password).toBe(password);
			expect(url.hostname).toBe('postgres');
		}
	});
});
