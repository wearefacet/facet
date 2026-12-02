// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { afterEach, describe, expect, it, vi } from 'vitest';
import { requestJson } from '../src/http.js';
import { currentMinLsn, formatLsn, observeLsn, parseLsn, resetLsn } from '../src/lsn.js';

const BASE = 'https://facet.example.com';

/** A response carrying an optional `X-Facet-LSN` header. */
function jsonResponse(status: number, body: unknown, lsn?: string): Response {
	const headers = new Headers();
	if (lsn !== undefined) {
		headers.set('x-facet-lsn', lsn);
	}
	return {
		ok: status >= 200 && status < 300,
		status,
		statusText: '',
		headers,
		text: async () => JSON.stringify(body)
	} as unknown as Response;
}

afterEach(() => resetLsn());

describe('LSN parsing', () => {
	it('parses the X/Y hex form', () => {
		expect(parseLsn('0/0')).toBe(0n);
		expect(parseLsn('0/3A1F2C8')).toBe(0x3a1f2c8n);
		expect(parseLsn('16/B374D848')).toBe((0x16n << 32n) | 0xb374d848n);
	});

	it('orders across the high 32 bits numerically, not as strings', () => {
		// "9/0" < "10/0" numerically, though "9/0" > "10/0" as strings.
		const nine = parseLsn('9/0')!;
		const ten = parseLsn('10/0')!;
		expect(nine < ten).toBe(true);
	});

	it('rejects malformed input without raising', () => {
		expect(parseLsn('')).toBeNull();
		expect(parseLsn('123')).toBeNull();
		expect(parseLsn('/')).toBeNull();
		expect(parseLsn('ZZ/0')).toBeNull();
		expect(parseLsn('100000000/0')).toBeNull(); // high half exceeds 32 bits
	});

	it('round-trips through formatLsn', () => {
		expect(formatLsn(parseLsn('16/B374D848')!)).toBe('16/B374D848');
	});
});

describe('session position', () => {
	it('keeps the highest position seen', () => {
		observeLsn('1/0');
		observeLsn('0/FF'); // lower than 1/0 — ignored
		expect(currentMinLsn()).toBe('1/0');
		observeLsn('2/0');
		expect(currentMinLsn()).toBe('2/0');
	});

	it('ignores a missing or malformed token', () => {
		observeLsn(undefined);
		observeLsn(null);
		observeLsn('garbage');
		expect(currentMinLsn()).toBeNull();
	});
});

describe('requestJson consistency headers', () => {
	it('sends X-Facet-Min-LSN once a position has been seen', async () => {
		observeLsn('5/0');
		const fetchImpl = vi.fn().mockResolvedValue(jsonResponse(200, { data: [], meta: {} }));
		await requestJson(BASE, '/Api/crm/Company', { fetchImpl });
		const init = fetchImpl.mock.calls[0][1] as RequestInit;
		expect((init.headers as Record<string, string>)['x-facet-min-lsn']).toBe('5/0');
	});

	it('sends no min-LSN header before any position is seen', async () => {
		const fetchImpl = vi.fn().mockResolvedValue(jsonResponse(200, { data: [], meta: {} }));
		await requestJson(BASE, '/Api/crm/Company', { fetchImpl });
		const init = fetchImpl.mock.calls[0][1] as RequestInit;
		expect((init.headers as Record<string, string>)['x-facet-min-lsn']).toBeUndefined();
	});

	it('records the X-Facet-LSN of a write response for the next read', async () => {
		const fetchImpl = vi
			.fn()
			.mockResolvedValueOnce(jsonResponse(201, { data: {}, meta: {} }, '7/1A'))
			.mockResolvedValueOnce(jsonResponse(200, { data: {}, meta: {} }));
		await requestJson(BASE, '/Api/crm/Company', { method: 'POST', json: {}, fetchImpl });
		await requestJson(BASE, '/Api/crm/Company/x', { fetchImpl });
		const secondInit = fetchImpl.mock.calls[1][1] as RequestInit;
		expect((secondInit.headers as Record<string, string>)['x-facet-min-lsn']).toBe('7/1A');
	});
});
