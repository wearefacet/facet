// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * The card/detail monogram: the title's first two word initials,
 * uppercased ("HR Core" → "HR"). Falls back to the first two characters
 * when the title has fewer than two alphabetic words, and to `::` when
 * there is nothing usable at all.
 */
export function monogram(title: string, name: string): string {
	const label = title || name;
	const initials = label
		.split(/\s+/)
		.filter((w) => /[a-zA-Z0-9]/.test(w[0] ?? ''))
		.map((w) => w[0].toUpperCase());
	if (initials.length >= 2) return initials.slice(0, 2).join('');
	return label.slice(0, 2).toUpperCase() || '::';
}
