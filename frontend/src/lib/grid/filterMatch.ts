// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Client-side filter matching for one grid row — the "hidden by filter"
 * marker's matcher. A created row that the active filter excludes stays in
 * the buffer (the R3 rule: a create never hides a row), dimmed until the
 * next rebuild; this helper answers whether it would have matched.
 *
 * The grammar mirrors the wire contract (`field__op` keys, a bare key =
 * `eq`) for the operators a created row can honestly evaluate in the
 * browser: the scalar comparisons over strings, numbers, and the money
 * `{ value, currency }` pair. Unknown operators, the `search` system key,
 * and fields the row does not carry all match — a filter the client cannot
 * evaluate must never dim a row that might be visible on the server.
 *
 * No DOM, no datasource — the Vitest `server` project covers the matching.
 */

function comparable(v: unknown): number | string | boolean | null {
	if (v == null) return null;
	if (typeof v === 'number') return v;
	if (typeof v === 'boolean') return v;
	if (typeof v === 'object' && 'value' in (v as Record<string, unknown>)) {
		// Money — compare on the amount; the currency rides eq/ne on the pair.
		const amount = Number((v as Record<string, unknown>).value);
		return Number.isFinite(amount) ? amount : String((v as Record<string, unknown>).value ?? '');
	}
	return String(v);
}

function cmp(a: number | string | boolean, b: number | string | boolean): number {
	if (typeof a === 'boolean' || typeof b === 'boolean') {
		// Booleans order false < true — the only comparison the type carries.
		return Number(a) - Number(b);
	}
	if (typeof a === 'number' && typeof b === 'number') return a - b;
	return String(a).localeCompare(String(b));
}

function matchesOp(cell: unknown, op: string, expected: unknown): boolean {
	const c = comparable(cell);
	switch (op) {
		case 'eq':
			return equalsValue(cell, expected);
		case 'ne':
			return !equalsValue(cell, expected);
		case 'match':
			return c != null && String(c).toLowerCase().includes(String(expected).toLowerCase());
		case 'starts_with':
			return c != null && String(c).toLowerCase().startsWith(String(expected).toLowerCase());
		case 'gt':
		case 'gte':
		case 'lt':
		case 'lte': {
			const e = comparable(expected);
			if (c == null || e == null) return true;
			const d = cmp(c, e);
			return op === 'gt' ? d > 0 : op === 'gte' ? d >= 0 : op === 'lt' ? d < 0 : d <= 0;
		}
		case 'between': {
			const bounds = Array.isArray(expected) ? expected : [];
			const lo = comparable(bounds[0]);
			const hi = comparable(bounds[1]);
			if (c == null || lo == null || hi == null) return true;
			return cmp(c, lo) >= 0 && cmp(c, hi) <= 0;
		}
		case 'in': {
			if (!Array.isArray(expected)) return true;
			// Reference ids compare by their bare tail: a stored value is the
			// qualified token (`crm.Company.<id>`) while the filter chip holds the
			// bare row id the picker returned.
			const want = new Set(expected.map((item) => String(comparable(item))));
			const own = comparable(cell);
			if (own == null) return false;
			const ownText = String(own);
			const bare = ownText.slice(ownText.lastIndexOf('.') + 1);
			return want.has(ownText) || want.has(bare);
		}
		default:
			// An operator the client does not evaluate (`currency`, the interval
			// family) — no dim rather than a wrong one.
			return true;
	}
}

/** Equality with the money pair's shape: an object expectation compares on
 *  its `value`; a scalar expectation compares on the cell's own comparable. */
function equalsValue(cell: unknown, expected: unknown): boolean {
	if (
		cell != null &&
		typeof cell === 'object' &&
		expected != null &&
		typeof expected === 'object'
	) {
		const cc = cell as Record<string, unknown>;
		const ec = expected as Record<string, unknown>;
		return cc.value === ec.value && (cc.currency ?? 'USD') === (ec.currency ?? 'USD');
	}
	const c = comparable(cell);
	const e = comparable(expected);
	return c !== null && e !== null && c === e;
}

/**
 * Whether one row satisfies the filter map. Undefined or empty filters
 * match everything; the `search` key (a server-side corpus query) matches —
 * the client cannot evaluate it.
 */
export function rowMatchesFilters(
	row: Record<string, unknown>,
	filters: Record<string, unknown> | undefined
): boolean {
	if (!filters) return true;
	for (const [rawKey, expected] of Object.entries(filters)) {
		if (expected == null || expected === '') continue;
		if (rawKey === 'search') continue;
		const sep = rawKey.indexOf('__');
		const field = sep >= 0 ? rawKey.slice(0, sep) : rawKey;
		const op = sep >= 0 ? rawKey.slice(sep + 2) : 'eq';
		if (!(field in row)) continue; // unknown field — no dim
		if (!matchesOp(row[field], op, expected)) return false;
	}
	return true;
}
