// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import {
	DEVICE_CODE_LENGTH,
	formatDeviceCode,
	normalizeDeviceCode,
	sanitizeDeviceCodeInput
} from './deviceCode.js';

describe('sanitizeDeviceCodeInput', () => {
	it('uppercases and keeps only the code alphabet', () => {
		expect(sanitizeDeviceCodeInput('bcdfghjk')).toBe('BCDFGHJK');
		expect(sanitizeDeviceCodeInput('BcDf-GhJk')).toBe('BCDFGHJK');
	});

	it('strips dashes, spaces, and other separators', () => {
		expect(sanitizeDeviceCodeInput('BCDF-GHJK')).toBe('BCDFGHJK');
		expect(sanitizeDeviceCodeInput(' BCDF GHJK ')).toBe('BCDFGHJK');
		expect(sanitizeDeviceCodeInput('BCDF\tGH\nJK')).toBe('BCDFGHJK');
	});

	it('drops vowels, digits, and punctuation (the field shows what is sent)', () => {
		expect(sanitizeDeviceCodeInput('AB2CD.EF')).toBe('BCDF');
	});

	it('caps the result at the code length', () => {
		expect(sanitizeDeviceCodeInput('BCDFGHJKLMNP')).toBe('BCDFGHJK');
	});

	it('maps input with no code characters to the empty string', () => {
		expect(sanitizeDeviceCodeInput('')).toBe('');
		expect(sanitizeDeviceCodeInput('---')).toBe('');
		expect(sanitizeDeviceCodeInput('aeiou 123')).toBe('');
	});
});

describe('formatDeviceCode', () => {
	it('inserts the dash after the fourth character', () => {
		expect(formatDeviceCode('BCDFGHJK')).toBe('BCDF-GHJK');
		expect(formatDeviceCode('BCDFG')).toBe('BCDF-G');
	});

	it('leaves values of four characters and below unshaped', () => {
		expect(formatDeviceCode('BCDF')).toBe('BCDF');
		expect(formatDeviceCode('BCD')).toBe('BCD');
		expect(formatDeviceCode('')).toBe('');
	});
});

describe('normalizeDeviceCode', () => {
	it('accepts the code with or without the dash, in any letter case', () => {
		expect(normalizeDeviceCode('BCDFGHJK')).toBe('BCDFGHJK');
		expect(normalizeDeviceCode('BCDF-GHJK')).toBe('BCDFGHJK');
		expect(normalizeDeviceCode('bcdf ghjk')).toBe('BCDFGHJK');
	});

	it('rejects a paste that carries surrounding text', () => {
		// Silent filtering could normalize a wrong, valid code — the strict
		// shape check rejects instead.
		expect(normalizeDeviceCode('Code: BCDF-GHJK — thank you')).toBeNull();
		expect(normalizeDeviceCode('User code: BCDF-GHJK')).toBeNull();
	});

	it('rejects a wrong length', () => {
		expect(normalizeDeviceCode('BCDFGHJ')).toBeNull();
		expect(normalizeDeviceCode('BCDFGHJKL')).toBeNull();
		expect(normalizeDeviceCode('BCDFGHJKLMNPQRSTVWXZ')).toBeNull();
	});

	it('rejects empty and separator-only input', () => {
		expect(normalizeDeviceCode('')).toBeNull();
		expect(normalizeDeviceCode('  --  ')).toBeNull();
	});

	it('rejects vowels and digits, at any position', () => {
		expect(normalizeDeviceCode('B0DFGHJK')).toBeNull();
		expect(normalizeDeviceCode('AAAAAAAA')).toBeNull();
		expect(normalizeDeviceCode('ABCDEFHJ')).toBeNull();
	});

	it('rejects non-string input defensively', () => {
		expect(normalizeDeviceCode(undefined as unknown as string)).toBeNull();
		expect(normalizeDeviceCode(null as unknown as string)).toBeNull();
		expect(normalizeDeviceCode(123 as unknown as string)).toBeNull();
	});

	it('matches the backend code length', () => {
		expect(DEVICE_CODE_LENGTH).toBe(8);
	});
});
