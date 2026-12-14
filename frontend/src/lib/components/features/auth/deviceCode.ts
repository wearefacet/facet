// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Device user-code normalization (RFC 8628 device authorization grant).
 *
 * The backend issues 8-character codes from the 20-letter vowel-free
 * alphabet `BCDFGHJKLMNPQRSTVWXZ` and presents them as `XXXX-XXXX`. Two
 * helpers share the work, with two different jobs:
 *
 * - `sanitizeDeviceCodeInput` — the keystroke filter for the entry field:
 *   uppercase, drop separators and every character outside the alphabet,
 *   cap at 8. The field always shows exactly what will be sent, so a paste
 *   that carries prose shows its leftover code letters instead of hiding
 *   them.
 * - `formatDeviceCode` — the display form: a dash after the fourth
 *   character.
 * - `normalizeDeviceCode` — the submit contract: separators are stripped,
 *   then the whole string must be exactly 8 alphabet characters. Returns
 *   the normalized code, or `null` when the shape is wrong — the caller
 *   shows the inline shape error instead of calling the lookup. Stray
 *   characters are rejected, never filtered silently: a filtered string
 *   could normalize into a different, valid code.
 */

/** Length of a device user code, as the backend issues it. */
export const DEVICE_CODE_LENGTH = 8;

/** The strict submit shape: exactly 8 code characters, nothing else. */
const DEVICE_CODE_PATTERN = /^[BCDFGHJKLMNPQRSTVWXZ]{8}$/;

/**
 * Filters raw user input down to code characters: uppercase, no separators,
 * alphabet only, capped at the code length. Pure — the entry field builds
 * its display value with it on every keystroke.
 */
export function sanitizeDeviceCodeInput(raw: string): string {
	return raw
		.toUpperCase()
		.replace(/[\s-]/g, '')
		.replace(/[^BCDFGHJKLMNPQRSTVWXZ]/g, '')
		.slice(0, DEVICE_CODE_LENGTH);
}

/**
 * Canonical display form of sanitized code characters: a dash after the
 * fourth character (`XXXX-XXXX`). Shorter values pass through unshaped.
 */
export function formatDeviceCode(sanitized: string): string {
	if (sanitized.length <= 4) return sanitized;
	return `${sanitized.slice(0, 4)}-${sanitized.slice(4)}`;
}

/**
 * Submit contract for the code-entry step: separators (dashes, whitespace)
 * are stripped, and the remainder must be exactly 8 alphabet characters.
 * Returns the normalized code, or `null` for any other shape — including
 * strings that carry stray characters around the code. Non-string input
 * (defensive) normalizes to `null`.
 */
export function normalizeDeviceCode(raw: string): string | null {
	if (typeof raw !== 'string') return null;
	const stripped = raw.toUpperCase().replace(/[\s-]/g, '');
	return DEVICE_CODE_PATTERN.test(stripped) ? stripped : null;
}
