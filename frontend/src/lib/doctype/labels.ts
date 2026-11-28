// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Disambiguate picker options whose labels collide.
 *
 * A `display_name` template routinely renders a shared trait — the booking's
 * client name, the employee's person name — so two distinct documents can
 * carry the same label (two bookings for one customer both read "Harbour
 * Events Ltd"). A reference picker then offers two indistinguishable rows:
 * picking one is a coin flip and keyboard selection between them looks
 * broken. When a label occurs more than once, every row carrying it gains a
 * parenthesized id suffix — the document's own id, which reads naturally
 * where ids are business keys (`BK-2026-0003`) and stays unambiguous where
 * they are not (ULIDs). Labels that occur once pass through untouched.
 *
 * @param items - The mapped options (any shape carrying a `label`).
 * @param idOf  - The item's document id, used for the suffix.
 * @returns A fresh array; colliding items are shallow copies with the
 *          suffixed label, so callers may treat the result as their own.
 */
export function disambiguateLabels<T extends { label: string }>(
	items: T[],
	idOf: (item: T) => string
): T[] {
	const counts = new Map<string, number>();
	for (const item of items) counts.set(item.label, (counts.get(item.label) ?? 0) + 1);
	return items.map((item) =>
		(counts.get(item.label) ?? 0) > 1 ? { ...item, label: `${item.label} (${idOf(item)})` } : item
	);
}
