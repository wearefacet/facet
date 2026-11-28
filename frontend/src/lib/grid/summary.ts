// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { FieldDef } from '$lib/doctype/types.js';
import type { GridColumnSummary } from '$lib/collectionView/types.js';

/**
 * The Σ row's values, computed client-side over the loaded rows (or over
 * the selected rows when the grid carries a selection).
 *
 * The grid no longer calls the backend field aggregates: the Σ answers from
 * the rows the buffer already holds, so continuous scroll and the merge-by-
 * id rule (rows never reorder on a fetch) never disagree with it. `count`
 * counts the scope's rows; the field aggregates walk the numeric values —
 * plain numbers for `integer` / `duration` / computed `data` cells, the
 * `{ value, currency }` amounts for `money`, bagged per currency.
 *
 * No DOM, no datasource — the Vitest `server` project covers the math.
 */

/** One Σ cell's resolved value. */
export interface FieldSummary {
	/** Number for plain numerics, `{ ticker => amount }` for money, `null`
	 *  for an aggregate over an empty set. */
	value: number | Record<string, string> | null;
	/** Rows that contributed to the value. */
	count: number;
}

export type SummaryKind = Exclude<GridColumnSummary, 'count'>;

/** One row's contribution for a column: a number, a `{ ticker, amount }`
 *  money pair, or nothing (an empty cell never counts). */
interface Contribution {
	amount?: number;
	ticker?: string;
}

function contributionOf(row: Record<string, unknown>, key: string): Contribution | null {
	const v = row[key];
	if (v == null) return null;
	if (typeof v === 'number') return Number.isFinite(v) ? { amount: v } : null;
	if (typeof v === 'object' && 'value' in (v as Record<string, unknown>)) {
		const amount = Number((v as Record<string, unknown>).value);
		if (!Number.isFinite(amount)) return null;
		return { amount, ticker: String((v as Record<string, unknown>).currency ?? 'USD') };
	}
	return null;
}

function round1(n: number): number {
	return Math.round(n * 10) / 10;
}

/**
 * One column's Σ over the scope rows. `sum` / `avg` / `min` / `max` reduce
 * the contributing values; money reduces per currency and renders the bag
 * as decimal strings (the backend aggregate's shape, so the grid's cell
 * renderer stays unchanged). An aggregate with no contributing value
 * answers `{ value: null }` — the empty Σ cell.
 */
export function computeSummary(
	kind: GridColumnSummary,
	key: string,
	field: FieldDef | null,
	rows: ReadonlyArray<Record<string, unknown>>
): FieldSummary {
	if (kind === 'count') {
		return { value: rows.length, count: rows.length };
	}
	const contributions: Contribution[] = [];
	for (const row of rows) {
		const c = contributionOf(row, key);
		if (c) contributions.push(c);
	}
	if (contributions.length === 0) return { value: null, count: rows.length };

	const isMoney = field?.type === 'money' || contributions.some((c) => c.ticker !== undefined);
	if (!isMoney) {
		const amounts = contributions.map((c) => c.amount ?? 0);
		let value: number;
		if (kind === 'sum') value = amounts.reduce((a, b) => a + b, 0);
		else if (kind === 'avg') value = amounts.reduce((a, b) => a + b, 0) / amounts.length;
		else if (kind === 'min') value = Math.min(...amounts);
		else value = Math.max(...amounts);
		return { value: kind === 'avg' ? round1(value) : value, count: contributions.length };
	}

	// Money — one bag per currency. The faithful sum stays in the data; the
	// rendered strings carry the same shape the backend aggregate produced.
	const bags = new Map<string, number[]>();
	for (const c of contributions) {
		const ticker = c.ticker ?? 'USD';
		const list = bags.get(ticker);
		if (list) list.push(c.amount ?? 0);
		else bags.set(ticker, [c.amount ?? 0]);
	}
	const value: Record<string, string> = {};
	for (const [ticker, amounts] of bags) {
		const total = amounts.reduce((a, b) => a + b, 0);
		value[ticker] = String(kind === 'avg' ? round1(total / amounts.length) : total);
	}
	return { value, count: contributions.length };
}

/**
 * Every Σ column of the view in one pass — the grid's Σ row reads this map
 * through the same `summaryText` renderer the server aggregates used.
 */
export function computeSummaries(
	columns: ReadonlyArray<{ key: string; summary?: GridColumnSummary }>,
	fieldOf: (key: string) => FieldDef | null,
	rows: ReadonlyArray<Record<string, unknown>>
): Map<string, FieldSummary> {
	const out = new Map<string, FieldSummary>();
	for (const col of columns) {
		if (!col.summary) continue;
		out.set(col.key, computeSummary(col.summary, col.key, fieldOf(col.key), rows));
	}
	return out;
}
