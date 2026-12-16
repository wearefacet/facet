// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Pure mapping between the role form's budget controls and the stored
 * `assistant_token_budget` value. The Unlimited checkbox owns the null:
 * checked means no cap (the save sends an explicit `null`), unchecked means
 * the input must parse into a non-negative integer — the exact form
 * (`500000`) or the compact k/m/b shorthand (`5m`, `1.5k`).
 */

/** The compact budget units and their scale, keyed lowercase. */
const UNIT_SCALES: Record<string, number> = { k: 1e3, m: 1e6, b: 1e9 };

/**
 * Parses the budget text input into its stored value. Accepts the exact
 * integer form (`500000`) and the compact shorthand — an optional unit
 * suffix `k` / `m` / `b`, case-insensitive, with an optional one-dot
 * decimal fraction (`5m`, `1.5k` → `1500`). The arithmetic stays in
 * integers until the final division, so `16.7k` resolves to exactly
 * `16700`; a fraction that does not land on whole tokens (`1.2345k`)
 * returns `null`, as does any malformed input. Callers must treat `null`
 * as a validation error.
 */
export function parseBudgetInput(input: string): number | null {
	const match = /^(\d+)(?:\.(\d+))?([kmb])?$/.exec(input.trim().toLowerCase());
	if (!match) return null;
	const scale = match[3] ? (UNIT_SCALES[match[3]] ?? 1) : 1;
	const digits = match[2] ?? '';
	const denominator = 10 ** digits.length;
	const numerator = Number(match[1] ?? '0') * scale * denominator + Number(digits || '0') * scale;
	const value = numerator / denominator;
	return Number.isInteger(value) && value >= 0 ? value : null;
}

/**
 * Formats a stored budget for the text input. `null`/`undefined`
 * (unlimited) maps to the empty string.
 */
export function budgetToInput(value: number | null | undefined): string {
	return value == null ? '' : String(value);
}

/**
 * Whether the current input may be saved. A checked Unlimited box
 * short-circuits (there is nothing to validate); otherwise the input must
 * parse (see `parseBudgetInput`).
 */
export function budgetInputValid(unlimited: boolean, input: string): boolean {
	if (unlimited) return true;
	return parseBudgetInput(input) !== null;
}

/**
 * The average daily spend a budget implies — the hint line under the
 * form's cap input. The budget spans a rolling 30-day window.
 */
export function budgetPerDay(value: number): number {
	return Math.round(value / 30);
}

/**
 * The hint text under the cap input: the daily average the typed budget
 * implies (through `parseBudgetInput`, so `50b` and `1.5k` work), in
 * compact k/m/b notation. Returns `null` when the input does not parse —
 * the caller hides the hint; the Unlimited switch stays the caller's
 * concern, as with the other budget mappings.
 */
export function budgetPerDayHint(input: string): string | null {
	const parsed = parseBudgetInput(input);
	if (parsed === null) return null;
	return compactTokenCount(budgetPerDay(parsed));
}

/** The compact units a token count may abbreviate to, largest first. */
const COMPACT_STEPS = [
	{ size: 1e9, suffix: 'b' },
	{ size: 1e6, suffix: 'm' },
	{ size: 1e3, suffix: 'k' }
] as const;

/**
 * Renders a token count in compact k/m/b notation — one decimal with the
 * trailing zero trimmed (`16667` → `16.7k`, `10000` → `10k`); under 1000
 * the count stays plain. A value whose one-decimal rounding reaches the
 * next unit moves there (`999950` → `1m`), so no text ever reads
 * `1000.0k`. Past the largest unit the exact integer returns unchanged —
 * a daily count that size is nonsense anyway.
 */
export function compactTokenCount(value: number): string {
	if (value < 1000) return String(value);
	for (const step of COMPACT_STEPS) {
		const units = Math.round((value / step.size) * 10) / 10;
		if (units >= 1 && units < 1000) return `${units.toFixed(1).replace(/\.0$/, '')}${step.suffix}`;
	}
	return String(value);
}

/**
 * Maps the form state onto the stored value. Unlimited maps to an explicit
 * `null` (the update pipeline restores explicit nulls from the patch).
 * Unchecked and valid maps to the parsed number. Unchecked and invalid maps
 * to `null` — callers must validate first.
 */
export function budgetInputToValue(unlimited: boolean, input: string): number | null {
	if (unlimited) return null;
	return parseBudgetInput(input);
}
