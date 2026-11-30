// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Resolve a projection actor id (`created_by` / `last_updated_by`) to a
 * display label.
 *
 * The backend mirrors `mutations.actioner_id` onto the projection. A signed-in
 * account's write stores the bare account ULID; a machine write stores a
 * readable principal name (`system`, `system:rollback`, `system:migration`,
 * …). The column is `null` when no actor survives (an old row, or a system
 * write the backend left unattributed).
 *
 * One rule applies wherever an actor renders (the peek drawer today):
 *
 *   - `null` → no label (the caller renders its "system" fallback);
 *   - a bare account ULID → the `iam.Account` display label (one show), the
 *     raw id when no label resolves;
 *   - a machine principal (`system:*`) → the raw name.
 *
 * `isAccountId` is the shared shape test — a 26-char Crockford base32 ULID.
 */

import type { DataDriver } from '$lib/datasource/driver.js';

/** Bare `iam.Account` id shape — 26-char Crockford base32 ULID. */
export const ACCOUNT_ID_PATTERN = /^[0-9A-HJKMNP-TV-Z]{26}$/;

/** True when `id` looks like a bare account ULID. */
export function isAccountId(id: string): boolean {
	return ACCOUNT_ID_PATTERN.test(id);
}

/**
 * Resolve an actor id to a display label. `null` in, `null` out. A machine
 * principal keeps its raw name. A bare account ULID resolves through one
 * `iam.Account` show: `meta.display_name`, then a non-empty `name`, then
 * `email`; the raw id shows when no label resolves or the show fails.
 */
export async function resolveActorIdLabel(
	driver: DataDriver,
	id: string | null | undefined
): Promise<string | null> {
	if (!id) return null;
	if (!isAccountId(id)) return id;
	try {
		const res = await driver.domain('iam').doctype('Account').doc(id).show();
		const content = res.data as Record<string, unknown>;
		return (
			res.meta.display_name ??
			(typeof content.name === 'string' && content.name.length > 0 ? content.name : undefined) ??
			(typeof content.email === 'string' && content.email.length > 0 ? content.email : undefined) ??
			id
		);
	} catch {
		return id;
	}
}
