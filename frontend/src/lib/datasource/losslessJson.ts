// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Lossless JSON for DataSource traffic.
 *
 * `JSON.parse` rounds integer literals past `Number.MAX_SAFE_INTEGER`
 * (2^53 - 1) to the nearest double, so Int64 values (up to 2^63 - 1) lose
 * digits. {@link parseLosslessJson} walks the raw response text and quotes
 * every integer literal past the safe range, so the parse delivers it as an
 * exact decimal string. All other tokens — small numbers, fractions,
 * exponents, strings — pass through unchanged.
 *
 * The write side mirrors it: {@link encodeLosslessIntFields} marks an
 * integer-family field's exact string in a diff, and
 * {@link stringifyLosslessJson} emits the marker as a raw JSON number —
 * the backend's integer validation takes a number only.
 */

const MAX_SAFE_DIGITS = String(Number.MAX_SAFE_INTEGER);

/** Report whether a decimal digit string names a value past the safe range. */
function exceedsSafeInteger(digits: string): boolean {
	if (digits.length !== MAX_SAFE_DIGITS.length) return digits.length > MAX_SAFE_DIGITS.length;
	return digits > MAX_SAFE_DIGITS;
}

/** A canonical JSON integer literal — an optional `-`, then digits with no
 *  leading zero (a single `0` alone is fine). */
const INT_LITERAL_RE = /^-?(0|[1-9]\d*)$/;

/**
 * An exact integer that must serialize as a raw JSON number.
 *
 * The write-side twin of the parse above: a model value the lossless parse
 * delivered as an exact decimal string (an Int64 past 2^53) rides the PATCH
 * as a numeric literal, so the backend's integer validation accepts it. The
 * literal never round-trips through `Number()` — that rounds past the safe
 * range and would change the value silently.
 */
export class LosslessInt {
	constructor(readonly literal: string) {
		if (!INT_LITERAL_RE.test(literal)) {
			throw new Error(`LosslessInt expects a canonical integer literal, got "${literal}"`);
		}
	}
}

function writeValue(value: unknown): string | undefined {
	if (value === undefined) return undefined;
	if (value === null) return 'null';
	if (typeof value === 'boolean' || typeof value === 'number' || typeof value === 'string') {
		return JSON.stringify(value);
	}
	if (value instanceof LosslessInt) return value.literal;
	if (Array.isArray(value)) {
		return `[${Array.from(value, (item) => (item === undefined ? 'null' : writeValue(item))).join(',')}]`;
	}
	const proto = Object.getPrototypeOf(value);
	if (proto === Object.prototype || proto === null) {
		const entries = Object.entries(value as Record<string, unknown>).filter(
			([, v]) => v !== undefined
		);
		return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${writeValue(v)}`).join(',')}}`;
	}
	// An exotic value (a `Date`, a class instance) keeps `JSON.stringify`'s
	// semantics — `toJSON` included. No write body carries a `LosslessInt`
	// nested inside one.
	return JSON.stringify(value) ?? 'null';
}

/**
 * Serialize a write body, honoring {@link LosslessInt} markers as raw JSON
 * numbers. Every other value follows `JSON.stringify`'s semantics — key
 * order, escaping, `undefined` handling included.
 */
export function stringifyLosslessJson(value: unknown): string | undefined {
	return writeValue(value);
}

/**
 * Prepare one cell diff for the wire: under an integer-family key (an
 * `integer` field, or `duration`'s seconds count) a canonical decimal string
 * is a lossless-parse artifact, so it becomes a {@link LosslessInt}. Digit
 * strings under any other key stay quoted — the wrap is keyed to the
 * declared field types, never to the value's shape. Returns the original
 * object when nothing wraps.
 */
export function encodeLosslessIntFields(
	diff: Record<string, unknown>,
	integerKeys: ReadonlySet<string>
): Record<string, unknown> {
	let out: Record<string, unknown> | null = null;
	for (const [key, value] of Object.entries(diff)) {
		if (integerKeys.has(key) && typeof value === 'string' && INT_LITERAL_RE.test(value)) {
			out ??= { ...diff };
			out[key] = new LosslessInt(value);
		}
	}
	return out ?? diff;
}

/** Return the end index of the string literal that opens at `start`. */
function scanStringEnd(text: string, start: number): number {
	let i = start + 1;
	while (i < text.length) {
		const ch = text[i];
		if (ch === '\\') i += 2;
		else if (ch === '"') return i + 1;
		else i += 1;
	}
	return i; // Unterminated — the parse rejects it, like JSON.parse would.
}

/** Return the end index of the number token that opens at `start`. */
function scanNumberEnd(text: string, start: number): number {
	let i = start + 1; // Step over the sign.
	while (i < text.length && text[i] >= '0' && text[i] <= '9') i += 1;
	if (text[i] === '.') {
		i += 1;
		while (i < text.length && text[i] >= '0' && text[i] <= '9') i += 1;
	}
	if (text[i] === 'e' || text[i] === 'E') {
		i += 1;
		if (text[i] === '+' || text[i] === '-') i += 1;
		while (i < text.length && text[i] >= '0' && text[i] <= '9') i += 1;
	}
	return i;
}

/**
 * Parse `text` and keep integers past the safe range as exact strings.
 *
 * The scanner knows string literals, so digits inside a string value never
 * change. The output goes to `JSON.parse`, which stays the validator for
 * every other grammar rule.
 */
export function parseLosslessJson(text: string): unknown {
	let out = '';
	let i = 0;
	while (i < text.length) {
		const ch = text[i];
		if (ch === '"') {
			const end = scanStringEnd(text, i);
			out += text.slice(i, end);
			i = end;
		} else if (ch === '-' || (ch >= '0' && ch <= '9')) {
			const end = scanNumberEnd(text, i);
			const literal = text.slice(i, end);
			const digits = ch === '-' ? literal.slice(1) : literal;
			// A JSON integer has no fraction and no exponent, and never starts
			// with a zero. Other spellings pass through for the parse to judge.
			const isInteger = !literal.includes('.') && !/[eE]/.test(literal);
			const isCanonical = digits.length === 1 || digits[0] !== '0';
			out += isInteger && isCanonical && exceedsSafeInteger(digits) ? `"${literal}"` : literal;
			i = end;
		} else {
			out += ch;
			i += 1;
		}
	}
	return JSON.parse(out);
}
