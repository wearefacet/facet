// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import {
	automaticHostFor,
	automaticOriginFor,
	deriveAutomaticHosts,
	deriveAutomaticOrigins,
	stripAutomaticOrigins,
	primaryAppOrigin,
	isValidSlug,
	SLUG_MAX_LENGTH
} from './appHosting.js';
import type { AppHostingConfig, AppHostingDomain } from './appTypes.js';

const config: AppHostingConfig = [
	{ scheme: 'https', host_pattern: '*.apps.example.test', port: null, exceptions: [] },
	{
		scheme: 'https',
		host_pattern: '*-app.example.test',
		port: null,
		exceptions: ['reserved-app.example.test']
	}
];

describe('appHosting — slug rule', () => {
	it('accepts DNS-safe labels and rejects bad shapes', () => {
		expect(isValidSlug('medtech')).toBe(true);
		expect(isValidSlug('time-off')).toBe(true);
		expect(isValidSlug('app2')).toBe(true);
		expect(isValidSlug('-leading')).toBe(false);
		expect(isValidSlug('trailing-')).toBe(false);
		expect(isValidSlug('has space')).toBe(false);
		expect(isValidSlug('UPPER')).toBe(false);
		expect(isValidSlug('')).toBe(false);
		expect(isValidSlug('a'.repeat(SLUG_MAX_LENGTH + 1))).toBe(false);
	});
});

describe('appHosting — derivation', () => {
	it('replaces the wildcard inside a subdomain label', () => {
		expect(automaticHostFor(config[0], 'medtech')).toBe('medtech.apps.example.test');
		expect(automaticHostFor(config[1], 'medtech')).toBe('medtech-app.example.test');
		expect(automaticOriginFor(config[0], 'medtech')).toBe('https://medtech.apps.example.test');
	});

	it('includes the configured port in the origin', () => {
		const withPort: AppHostingDomain = {
			scheme: 'https',
			host_pattern: '*.apps.localhost',
			port: 3443,
			exceptions: []
		};
		expect(automaticOriginFor(withPort, 'medtech')).toBe('https://medtech.apps.localhost:3443');
	});

	it('skips exceptions and invalid slugs', () => {
		expect(automaticHostFor(config[1], 'reserved')).toBeNull();
		expect(automaticHostFor(config[0], 'Bad Slug')).toBeNull();
	});

	it('derives the full ordered, de-duplicated lists', () => {
		expect(deriveAutomaticHosts(config, 'medtech')).toEqual([
			'medtech.apps.example.test',
			'medtech-app.example.test'
		]);
		expect(deriveAutomaticOrigins(config, 'medtech')).toEqual([
			'https://medtech.apps.example.test',
			'https://medtech-app.example.test'
		]);
	});

	it('strips automatic origins from stored lists', () => {
		expect(
			stripAutomaticOrigins(
				['https://medtech.apps.example.test', 'http://localhost:5173'],
				['https://medtech.apps.example.test']
			)
		).toEqual(['http://localhost:5173']);
	});

	it('picks the automatic origin first, then the custom host', () => {
		expect(primaryAppOrigin({ slug: 'medtech', no_asset: false }, config)).toBe(
			'https://medtech.apps.example.test'
		);
		expect(primaryAppOrigin({ slug: 'medtech', no_asset: false, host: 'hr.example.com' }, [])).toBe(
			'https://hr.example.com'
		);
		expect(
			primaryAppOrigin({ slug: 'medtech', no_asset: true, host: 'hr.example.com' }, config)
		).toBeNull();
	});
});
