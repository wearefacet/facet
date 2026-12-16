// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect, vi, beforeEach } from 'vitest';

// The restore wiring only needs to observe the subscribe call and the
// cleanup it returns; the socket client itself is covered by
// `documentSocket.spec.ts`. The factory reads the spies lazily so the
// hoisted mock does not touch them before they are initialised.
vi.mock('./documentSocket.svelte.js', () => ({
	subscribeDocumentRefresh: vi.fn(() => cleanupSpy)
}));

import { subscribeDocumentRefresh } from './documentSocket.svelte.js';
import { subscribeDocumentRestore } from './documentRestore.js';

const cleanupSpy = vi.fn();
const mockSubscribe = vi.mocked(subscribeDocumentRefresh);

const SHOW_ROUTE = '/[domain=notApi]/[doctype]/[id]';
const EDIT_ROUTE = '/[domain=notApi]/[doctype]/[id]/edit';
const params = { domain: 'hr', doctype: 'Employee', id: 'hr.Employee.e1' };

beforeEach(() => {
	vi.clearAllMocks();
});

/**
 * RESTORE-STUCK-01: the show page's live subscription unmounts when the 410
 * error page renders, so a later restore had no subscriber to re-run the
 * load. The error page keeps its own subscription for the deleted document.
 */
describe('subscribeDocumentRestore — the 410 error page keeps a live subscription', () => {
	it('subscribes the document channel on a 410 show page', () => {
		const refresh = vi.fn();

		const cleanup = subscribeDocumentRestore({
			kind: '410',
			routeId: SHOW_ROUTE,
			params,
			refresh
		});

		expect(mockSubscribe).toHaveBeenCalledOnce();
		expect(mockSubscribe).toHaveBeenCalledWith({
			domain: 'hr',
			docType: 'Employee',
			docId: 'hr.Employee.e1',
			refresh
		});
		expect(cleanup).toBe(cleanupSpy);
	});

	it('subscribes the document channel on a 410 edit page', () => {
		subscribeDocumentRestore({ kind: '410', routeId: EDIT_ROUTE, params, refresh: vi.fn() });

		expect(mockSubscribe).toHaveBeenCalledOnce();
		expect(mockSubscribe).toHaveBeenCalledWith(
			expect.objectContaining({ docId: 'hr.Employee.e1' })
		);
	});

	it('keeps no subscription on a 404 or 500 page', () => {
		expect(
			subscribeDocumentRestore({ kind: '404', routeId: SHOW_ROUTE, params, refresh: vi.fn() })
		).toBeUndefined();
		expect(
			subscribeDocumentRestore({ kind: '500', routeId: SHOW_ROUTE, params, refresh: vi.fn() })
		).toBeUndefined();
		expect(mockSubscribe).not.toHaveBeenCalled();
	});

	it('keeps no subscription when the route is not a document route', () => {
		expect(
			subscribeDocumentRestore({
				kind: '410',
				routeId: '/[domain=notApi]/[doctype]',
				params,
				refresh: vi.fn()
			})
		).toBeUndefined();
		expect(mockSubscribe).not.toHaveBeenCalled();
	});

	it('keeps no subscription when the router lost the params', () => {
		expect(
			subscribeDocumentRestore({ kind: '410', routeId: SHOW_ROUTE, params: {}, refresh: vi.fn() })
		).toBeUndefined();
		expect(mockSubscribe).not.toHaveBeenCalled();
	});
});
