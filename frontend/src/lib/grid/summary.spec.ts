// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import { computeSummary, computeSummaries } from './summary.js';
import type { FieldDef } from '$lib/doctype/types.js';

/**
 * Unit tests for the grid's client-side Σ — the scope reduction (selected
 * or loaded rows) happens in the component; these cover the per-column
 * math: count, the numeric aggregates, the per-currency money bags, and
 * the empty-cell rules.
 */

const money: FieldDef = { key: 'value', type: 'money' };
const integer: FieldDef = { key: 'probability', type: 'integer' };
const plain: FieldDef = null as unknown as FieldDef;

describe('computeSummary', () => {
	it('count answers the scope size regardless of empty cells', () => {
		const rows = [{ a: 1 }, { a: null }, {}];
		expect(computeSummary('count', 'a', integer, rows)).toEqual({ value: 3, count: 3 });
	});

	it('sum and avg reduce plain numbers', () => {
		const rows = [{ p: 50 }, { p: 80 }, { p: 10 }, { p: 40 }];
		expect(computeSummary('sum', 'p', integer, rows)).toEqual({ value: 180, count: 4 });
		expect(computeSummary('avg', 'p', integer, rows)).toEqual({ value: 45, count: 4 });
	});

	it('avg rounds to one decimal', () => {
		const rows = [
			{ p: 50 },
			{ p: 80 },
			{ p: 10 },
			{ p: 25 },
			{ p: 40 },
			{ p: 90 },
			{ p: 10 },
			{ p: 30 }
		];
		expect(computeSummary('avg', 'p', integer, rows)).toEqual({ value: 41.9, count: 8 });
	});

	it('min and max answer the extremes', () => {
		const rows = [{ p: 50 }, { p: 10 }, { p: 90 }];
		expect(computeSummary('min', 'p', integer, rows)).toEqual({ value: 10, count: 3 });
		expect(computeSummary('max', 'p', integer, rows)).toEqual({ value: 90, count: 3 });
	});

	it('computed data cells with plain numbers aggregate like numerics', () => {
		const rows = [{ w: 65000 }, { w: 36000 }, { w: 8500 }];
		expect(computeSummary('sum', 'w', plain, rows)).toEqual({ value: 109500, count: 3 });
	});

	it('money bags per currency and renders decimal strings', () => {
		const rows = [
			{ value: { value: '45000', currency: 'EUR' } },
			{ value: { value: '68000', currency: 'EUR' } },
			{ value: { value: '130000', currency: 'USD' } }
		];
		expect(computeSummary('sum', 'value', money, rows)).toEqual({
			value: { EUR: '113000', USD: '130000' },
			count: 3
		});
	});

	it('money avg divides per currency', () => {
		const rows = [
			{ value: { value: '100', currency: 'EUR' } },
			{ value: { value: '201', currency: 'EUR' } }
		];
		expect(computeSummary('avg', 'value', money, rows)).toEqual({
			value: { EUR: '150.5' },
			count: 2
		});
	});

	it('an aggregate over no contributing value answers null', () => {
		expect(computeSummary('sum', 'p', integer, [{ p: null }, {}])).toEqual({
			value: null,
			count: 2
		});
		expect(computeSummary('sum', 'p', integer, [])).toEqual({ value: null, count: 0 });
	});

	it('empty cells never count toward a field aggregate', () => {
		const rows = [{ p: 10 }, { p: null }, {}, { p: 30 }];
		expect(computeSummary('sum', 'p', integer, rows)).toEqual({ value: 40, count: 2 });
	});
});

describe('computeSummaries', () => {
	it('answers one entry per summary column and skips the rest', () => {
		const rows = [{ p: 10, w: 5 }];
		const map = computeSummaries(
			[
				{ key: 'p', summary: 'sum' },
				{ key: 'title', summary: undefined },
				{ key: 'w', summary: 'max' }
			],
			(key) => (key === 'p' ? integer : plain),
			rows
		);
		expect(map.size).toBe(2);
		expect(map.get('p')).toEqual({ value: 10, count: 1 });
		expect(map.get('w')).toEqual({ value: 5, count: 1 });
	});
});
