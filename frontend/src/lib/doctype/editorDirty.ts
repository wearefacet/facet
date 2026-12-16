// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Dirty check for the doctype editor's working copy.
 *
 * The editor holds a working copy of the doctype definition and persists it
 * only on an explicit Save. This module answers "does the working copy differ
 * from the record it was seeded from?" so the shared unsaved-edits gate can
 * guard a departure. It compares the save body the editor would send, so a
 * change the serializer normalizes away never counts as dirty.
 */

import { parseDoctypeDef, type DoctypeDef } from './types.js';
import { serializeDoctypeDef } from './serialize.js';

/**
 * Apply the editor's empty-string coalescing to a freshly parsed working copy.
 *
 * `color`, `icon`, `label`, `plural_label` and `script` are optional on
 * `DoctypeDef`, but the bindable inputs reject `undefined` when their prop has
 * a fallback. The editor coalesces them to `''` so the bindings always see a
 * defined string. The baseline applies the same rule, so an untouched copy
 * compares equal to the record it was seeded from.
 */
export function normalizeWorkingCopy(def: DoctypeDef): DoctypeDef {
	def.color ??= '';
	def.icon ??= '';
	def.label ??= '';
	def.plural_label ??= '';
	def.script ??= '';
	def.migrations ??= {};
	return def;
}

/**
 * Build the `PUT /Api/core/DocType/:id` body from the working copy.
 *
 * The template keys ride the body explicitly: a filled input writes the
 * template, an empty one deletes the key (absent is the backend's empty
 * state). A whitespace-only input counts as empty.
 */
export function buildDoctypeSaveBody(
	def: DoctypeDef,
	preserved: Record<string, unknown>,
	displayName: string,
	search: string
): Record<string, unknown> {
	const body = serializeDoctypeDef(def, preserved);
	if (displayName.trim()) body.display_name = displayName;
	else delete body.display_name;
	if (search.trim()) body.search = search;
	else delete body.search;
	return body;
}

/** True when the working copy differs from the record it was seeded from. */
export function doctypeEditorDirty(
	def: DoctypeDef,
	preserved: Record<string, unknown>,
	displayName: string,
	search: string
): boolean {
	const baseline = buildDoctypeSaveBody(
		normalizeWorkingCopy(parseDoctypeDef(preserved)),
		preserved,
		typeof preserved['display_name'] === 'string' ? preserved['display_name'] : '',
		typeof preserved['search'] === 'string' ? preserved['search'] : ''
	);
	const current = buildDoctypeSaveBody(def, preserved, displayName, search);
	return !deepEqual(current, baseline);
}

function deepEqual(a: unknown, b: unknown): boolean {
	if (a === b) return true;
	if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null) return false;
	if (Array.isArray(a) || Array.isArray(b)) {
		if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
		return a.every((value, index) => deepEqual(value, b[index]));
	}
	const left = a as Record<string, unknown>;
	const right = b as Record<string, unknown>;
	const leftKeys = Object.keys(left);
	const rightKeys = Object.keys(right);
	if (leftKeys.length !== rightKeys.length) return false;
	return leftKeys.every(
		(key) => Object.prototype.hasOwnProperty.call(right, key) && deepEqual(left[key], right[key])
	);
}
