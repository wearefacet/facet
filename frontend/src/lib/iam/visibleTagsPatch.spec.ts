// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { visibleTagsPatch } from './roleTags.js';

// F11-N1: the document update is an RFC 7386 merge patch, so a key the patch
// omits keeps its stored value. A removed tag entry must travel as an explicit
// `null` or the revocation never lands.
describe('visibleTagsPatch', () => {
	it('sends every working entry as-is', () => {
		expect(visibleTagsPatch({ '*.*': ['default'], 'crm.Deal': ['finance'] }, {})).toEqual({
			'*.*': ['default'],
			'crm.Deal': ['finance']
		});
	});

	it('sends an explicit null for a removed per-doctype entry', () => {
		const working = { '*.*': ['default'] };
		const committed = { '*.*': ['default'], 'crm.Deal': ['finance'] };
		expect(visibleTagsPatch(working, committed)).toEqual({
			'*.*': ['default'],
			'crm.Deal': null
		});
	});

	it('sends an explicit null for a removed baseline entry', () => {
		const working = { 'crm.Deal': ['finance'] };
		const committed = { '*.*': ['default'], 'crm.Deal': ['finance'] };
		expect(visibleTagsPatch(working, committed)).toEqual({
			'crm.Deal': ['finance'],
			'*.*': null
		});
	});

	it('keeps a changed entry as its new value, never null', () => {
		const working = { 'crm.Deal': ['finance', 'pay'] };
		const committed = { 'crm.Deal': ['finance'] };
		expect(visibleTagsPatch(working, committed)).toEqual({
			'crm.Deal': ['finance', 'pay']
		});
	});

	it('copies the tag arrays so a later working-map edit does not leak in', () => {
		const working = { 'crm.Deal': ['finance'] };
		const patch = visibleTagsPatch(working, {});
		working['crm.Deal'].push('pay');
		expect(patch['crm.Deal']).toEqual(['finance']);
	});
});
