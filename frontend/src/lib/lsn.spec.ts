// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { afterEach, describe, expect, it } from 'vitest';
import { currentMinLsn, formatLsn, observeLsn, parseLsn, resetLsn } from './lsn.js';

afterEach(() => resetLsn());

describe('lsn — parsing', () => {
	it('parses the X/Y hex form', () => {
		expect(parseLsn('0/0')).toBe(0n);
		expect(parseLsn('0/3A1F2C8')).toBe(0x3a1f2c8n);
		expect(parseLsn('16/B374D848')).toBe((0x16n << 32n) | 0xb374d848n);
	});

	it('orders across the high 32 bits numerically, not as strings', () => {
		// "9/0" < "10/0" numerically, though "9/0" > "10/0" as strings.
		expect(parseLsn('9/0')! < parseLsn('10/0')!).toBe(true);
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

describe('lsn — session position', () => {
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

	it('clears the tracked position', () => {
		observeLsn('5/0');
		resetLsn();
		expect(currentMinLsn()).toBeNull();
	});
});
