// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { FieldDef, FieldType } from '$lib/doctype/types.js';

/**
 * Field-type capabilities of the grid surface, in one place — the sets both
 * the surface (`Grid.svelte`) and the view editor's grid step read.
 */

/**
 * The field types a grid cell can write — the set the per-type cell
 * editors (`grid/editors/`) cover. Containers, `data`, `file`, `secret`,
 * and `any` never edit in the grid — the peek drawer owns them.
 */
export const WRITABLE_FIELD_TYPES: ReadonlySet<FieldType> = new Set([
	'string',
	'longtext',
	'integer',
	'money',
	'date',
	'datetime',
	'period',
	'dateperiod',
	'enum',
	'boolean',
	'reference',
	'color',
	'duration',
	'phone',
	'url'
]);

/**
 * Field-level writability — the type gate plus the schema flags. A
 * replicated field is a server-copied value (the replication system pulls
 * it from the source document), so a caller write answers 422 — it never
 * edits. The grid also gates per column (`editable: false`) and per row
 * (the 403 lock); the system timestamp columns never edit.
 */
export function isWritableField(fieldDef: FieldDef): boolean {
	return (
		WRITABLE_FIELD_TYPES.has(fieldDef.type) &&
		!fieldDef.read_only &&
		!fieldDef.write_only &&
		!fieldDef.replicate
	);
}
