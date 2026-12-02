// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Header text for one saved-view column.
 *
 * A `core.CollectionView` column stores `{ key, label?, … }` and `label` is
 * optional. A view written by the editor resolves `key → title` before it
 * saves; a view written by REST, an agent, or an import stores the key alone.
 * One rule applies at render time so both doors show the same header:
 *
 * `label ?? field.title ?? humanize(key)`
 *
 * The humanized key reads better than the raw uppercased key (`f_string` →
 * `F String`, not `F_STRING`). An unknown key (a removed field) falls back to
 * its humanized form.
 *
 * The system `parent_id` column on an owned child resolves to the parent
 * doctype's name (`member_of`, e.g. `Booking`) — the header names the
 * documents the column links to, not the plumbing key.
 */

import { humanize, type DoctypeDef } from './types.js';
import { SYSTEM_ACTOR_FIELD_DEFS } from './filters.js';

export function resolveColumnLabel(
	def: DoctypeDef,
	key: string,
	label: string | undefined
): string {
	if (label !== undefined) return label;
	if (key === 'parent_id' && def.member_of) return def.member_of;
	const field = def.fields.find((f) => f.key === key);
	if (field) return field.title ?? humanize(key);
	// System actor columns are not in the schema but carry a curated title
	// (`Created By` / `Last Updated By`) — prefer it over the humanized key.
	const system = SYSTEM_ACTOR_FIELD_DEFS.find((f) => f.key === key);
	if (system?.title) return system.title;
	return humanize(key);
}
