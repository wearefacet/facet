// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';

import {
	LosslessInt,
	encodeLosslessIntFields,
	parseLosslessJson,
	stringifyLosslessJson
} from './losslessJson.js';

/**
 * Unit tests for the lossless JSON parse.
 *
 * DocumentDataSource reads every API response through parseLosslessJson.
 * Plain JSON.parse rounds integers past Number.MAX_SAFE_INTEGER to the
 * nearest double, so Int64 values lose digits before render. The parse
 * quotes such literals, so they arrive as exact decimal strings.
 */

describe('parseLosslessJson — integers past the safe range', () => {
	it('keeps the Int64 minimum exact as a string', () => {
		expect(parseLosslessJson('-9223372036854775808')).toBe('-9223372036854775808');
	});

	it('keeps the Int64 maximum exact as a string', () => {
		expect(parseLosslessJson('9223372036854775807')).toBe('9223372036854775807');
	});

	it('keeps the first unsafe integer exact as a string, signed or not', () => {
		expect(parseLosslessJson('9007199254740993')).toBe('9007199254740993');
		expect(parseLosslessJson('-9007199254740993')).toBe('-9007199254740993');
	});

	it('keeps MAX_SAFE_INTEGER itself a number', () => {
		const value = parseLosslessJson('9007199254740991') as number;
		expect(value).toBe(9007199254740991);
		expect(typeof value).toBe('number');
	});

	it('prints the parsed Int64 verbatim through String, like the table cell', () => {
		const value = parseLosslessJson('-9223372036854775808') as string;
		expect(String(value)).toBe('-9223372036854775808');
	});
});

describe('parseLosslessJson — numbers inside the safe range', () => {
	it('keeps small integers numbers', () => {
		const value = parseLosslessJson('[0, 18, -5, 1000000]') as number[];
		expect(value).toEqual([0, 18, -5, 1000000]);
		expect(value.every((v) => typeof v === 'number')).toBe(true);
	});

	it('keeps fraction forms numbers', () => {
		const value = parseLosslessJson('[3.14, -2.5, 2.0]') as number[];
		expect(value).toEqual([3.14, -2.5, 2]);
	});

	it('keeps exponent forms numbers', () => {
		const value = parseLosslessJson('[1e21, 2.5e-3, 9.2e18]') as number[];
		expect(value).toEqual([1e21, 0.0025, 9.2e18]);
	});

	it('keeps negative zero a number', () => {
		const value = parseLosslessJson('-0') as number;
		expect(Object.is(value, -0)).toBe(true);
	});

	it('keeps null, true and false their own values', () => {
		const value = parseLosslessJson('[null, true, false]') as unknown[];
		expect(value).toEqual([null, true, false]);
	});
});

describe('parseLosslessJson — strings', () => {
	it('never touches digits inside a string value', () => {
		const value = parseLosslessJson('{"note":"id 9223372036854775807 stays text"}') as Record<
			string,
			string
		>;
		expect(value.note).toBe('id 9223372036854775807 stays text');
	});

	it('handles an escaped quote around digits inside a string', () => {
		const value = parseLosslessJson('{"esc":"line\\"9223372036854775807\\""}') as Record<
			string,
			string
		>;
		expect(value.esc).toBe('line"9223372036854775807"');
	});

	it('handles a unicode escape that yields a digit inside a string', () => {
		const value = parseLosslessJson('"\\u0039223372036854775807"') as string;
		expect(value).toBe('9223372036854775807');
	});
});

describe('parseLosslessJson — structure', () => {
	it('walks nested objects and arrays', () => {
		const value = parseLosslessJson(
			'{"data":{"rows":[{"v":9223372036854775807},{"v":[9007199254740993]}]},"meta":{"count":2,"more":false}}'
		) as { data: { rows: Array<{ v: unknown }> }; meta: { count: number; more: boolean } };
		expect(value.data.rows[0].v).toBe('9223372036854775807');
		expect(value.data.rows[1].v).toEqual(['9007199254740993']);
		expect(value.meta).toEqual({ count: 2, more: false });
	});

	it('keeps adjacent tokens apart with no whitespace', () => {
		const value = parseLosslessJson('[9007199254740992,"9223372036854775807",18]') as unknown[];
		expect(value[0]).toBe('9007199254740992');
		expect(value[1]).toBe('9223372036854775807');
		expect(value[2]).toBe(18);
	});

	it('mirrors the { data, meta } list envelope of a real response', () => {
		const value = parseLosslessJson(
			'{"data":[{"data":{"balance":-9223372036854775808},"meta":{"id":"hr.Employee.1"}}],"meta":{"count":1,"more":false}}'
		) as { data: Array<{ data: { balance: string }; meta: { id: string } }> };
		expect(String(value.data[0].data.balance)).toBe('-9223372036854775808');
	});

	it('ignores whitespace around tokens', () => {
		const value = parseLosslessJson('  [ 18 , 9007199254740993 ]  ') as unknown[];
		expect(value).toEqual([18, '9007199254740993']);
	});
});

describe('parseLosslessJson — invalid input', () => {
	it('still rejects malformed JSON', () => {
		expect(() => parseLosslessJson('nope')).toThrow(SyntaxError);
		expect(() => parseLosslessJson('[01]')).toThrow(SyntaxError);
		expect(() => parseLosslessJson('{"a":9223372036854775808')).toThrow(SyntaxError);
	});

	it('leaves a leading-zero literal verbatim, so the parse rejects it', () => {
		expect(() => parseLosslessJson('[0079223372036854775808]')).toThrow(SyntaxError);
	});
});

describe('LosslessInt', () => {
	it('accepts canonical integer literals, signed or not', () => {
		expect(new LosslessInt('0').literal).toBe('0');
		expect(new LosslessInt('9007199254740993').literal).toBe('9007199254740993');
		expect(new LosslessInt('-9223372036854775808').literal).toBe('-9223372036854775808');
	});

	it('refuses every non-canonical spelling', () => {
		expect(() => new LosslessInt('007')).toThrow();
		expect(() => new LosslessInt('1.5')).toThrow();
		expect(() => new LosslessInt('1e3')).toThrow();
		expect(() => new LosslessInt('+1')).toThrow();
		expect(() => new LosslessInt('--1')).toThrow();
		expect(() => new LosslessInt('')).toThrow();
		expect(() => new LosslessInt('abc')).toThrow();
	});
});

describe('stringifyLosslessJson', () => {
	it('emits a LosslessInt as a raw JSON number, never quoted', () => {
		expect(stringifyLosslessJson({ f_int: new LosslessInt('-9223372036854775808') })).toBe(
			'{"f_int":-9223372036854775808}'
		);
	});

	it('keeps digit strings quoted — a text field never becomes a number', () => {
		expect(stringifyLosslessJson({ note: '9223372036854775807' })).toBe(
			'{"note":"9223372036854775807"}'
		);
	});

	it('matches JSON.stringify for JSON-safe values without markers', () => {
		const value = { a: 1, b: 'x"y\n', c: [1, 2.5, null, true, []], d: { e: 'é→' }, f: {}, g: 0 };
		expect(stringifyLosslessJson(value)).toBe(JSON.stringify(value));
	});

	it('round-trips a marker through the lossless parse as an exact string', () => {
		const text = stringifyLosslessJson({ v: new LosslessInt('9223372036854775807') }) as string;
		expect(parseLosslessJson(text)).toEqual({ v: '9223372036854775807' });
	});

	it('keeps the money and period object shapes verbatim', () => {
		const body = {
			f_money: { value: '85000.00', currency: 'USD' },
			f_period: { start: '2026-01-01T00:00:00Z', end: '2026-01-02T00:00:00Z' }
		};
		expect(stringifyLosslessJson(body)).toBe(JSON.stringify(body));
	});

	it('drops undefined object values and nulls array slots like JSON.stringify', () => {
		expect(stringifyLosslessJson({ a: undefined, b: null })).toBe('{"b":null}');
		expect(stringifyLosslessJson([undefined, 1])).toBe('[null,1]');
	});

	it('serializes a bare scalar at the top level', () => {
		expect(stringifyLosslessJson(42)).toBe('42');
		expect(stringifyLosslessJson('x')).toBe('"x"');
		expect(stringifyLosslessJson(null)).toBe('null');
		expect(stringifyLosslessJson(undefined)).toBeUndefined();
	});
});

describe('encodeLosslessIntFields', () => {
	const keys = new Set(['f_int', 'f_duration']);

	it('wraps a canonical integer string under an integer-family key', () => {
		const wire = encodeLosslessIntFields(
			{ f_int: '-9223372036854775808', f_string: 'S-edge' },
			keys
		);
		expect(wire.f_string).toBe('S-edge');
		expect(wire.f_int).toBeInstanceOf(LosslessInt);
		expect((wire.f_int as LosslessInt).literal).toBe('-9223372036854775808');
	});

	it('wraps a duration seconds string the same way', () => {
		const wire = encodeLosslessIntFields({ f_duration: '9007199254740993' }, keys);
		expect((wire.f_duration as LosslessInt).literal).toBe('9007199254740993');
	});

	it('keeps digit strings under other keys quoted', () => {
		const wire = encodeLosslessIntFields({ note: '9223372036854775807' }, keys);
		expect(wire.note).toBe('9223372036854775807');
	});

	it('passes numbers, null, and non-canonical text through untouched', () => {
		const diff = { f_int: 5, f_duration: null, other: '1,234' };
		expect(encodeLosslessIntFields(diff, keys)).toEqual(diff);
	});

	it('returns the original object when nothing wraps', () => {
		const diff = { f_string: 'x' };
		expect(encodeLosslessIntFields(diff, keys)).toBe(diff);
	});

	it('does not mutate the diff it wraps', () => {
		const diff = { f_int: '9007199254740993' };
		encodeLosslessIntFields(diff, keys);
		expect(diff.f_int).toBe('9007199254740993');
	});
});
