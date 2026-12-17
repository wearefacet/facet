// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import { summarizeAppGrants, domainLabel } from './appSummary.js';
import { levelToActions } from './appGrantsMapping.js';
import type { AppGrant } from './appTypes.js';

describe('appSummary — summarizeAppGrants', () => {
	it('counts distinct doctypes, domains, and canonical actions', () => {
		const grants: AppGrant[] = [
			{ target: 'medtech.Patient', actions: levelToActions('write') },
			{ target: 'medtech.Visit', actions: levelToActions('read') },
			{ target: 'iam.Account', actions: levelToActions('read') }
		];
		const summary = summarizeAppGrants(grants);
		expect(summary.doctypes).toBe(3);
		expect(summary.domains).toEqual([
			{ domain: 'medtech', count: 2 },
			{ domain: 'iam', count: 1 }
		]);
		expect(summary.actions).toBe(3);
	});

	it('handles missing grants and labels domains', () => {
		expect(summarizeAppGrants(undefined)).toEqual({ doctypes: 0, domains: [], actions: 0 });
		expect(domainLabel('medtech')).toBe('Medtech');
	});
});
