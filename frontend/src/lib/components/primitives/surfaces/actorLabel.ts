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
 * One rule applies wherever an actor renders (the peek drawer and the table /
 * grid actor columns):
 *
 *   - `null` → no label (the caller renders its "system" fallback);
 *   - a bare account ULID → the `iam.Account` display label (one show), the
 *     raw id when no label resolves;
 *   - a machine principal (`system`, `system:rollback`, `system:migration`,
 *     …) → the localized system label (`m.common_system`), never a reference.
 *
 * `isAccountId` is the shared shape test — a 26-char Crockford base32 ULID.
 * `isMachinePrincipal` is the inverse shape test — any non-empty id that is
 * not an account ULID names a machine principal, so it must never render as
 * an `iam.Account` capsule (the show would fail and paint a broken cell).
 */

import * as m from '$lib/paraglide/messages';

import type { DataDriver } from '$lib/datasource/driver.js';

/** Bare `iam.Account` id shape — 26-char Crockford base32 ULID. */
export const ACCOUNT_ID_PATTERN = /^[0-9A-HJKMNP-TV-Z]{26}$/;

/** True when `id` looks like a bare account ULID. */
export function isAccountId(id: string): boolean {
	return ACCOUNT_ID_PATTERN.test(id);
}

/**
 * True when `id` names a machine principal (`system`, `system:rollback`, …)
 * rather than an account. A non-empty id that is not a bare account ULID is a
 * principal name, so it resolves to a plain label and never to a capsule.
 */
export function isMachinePrincipal(id: string | null | undefined): id is string {
	return !!id && !isAccountId(id);
}

/**
 * The display label for an actor that must render without a fetch: `null` →
 * no label (the caller shows its own system fallback), a machine principal →
 * the localized system label, a bare account ULID → the raw id (the caller
 * hydrates the account label through `resolveActorIdLabel`).
 */
export function actorFallbackLabel(id: string | null | undefined): string | null {
	if (!id) return null;
	if (isMachinePrincipal(id)) return m.common_system();
	return id;
}

/**
 * Resolve an actor id to a display label. `null` in, `null` out. A machine
 * principal renders the localized system label (`m.common_system`). A bare
 * account ULID resolves through one `iam.Account` show: `meta.display_name`,
 * then a non-empty `name`, then `email`; the raw id shows when no label
 * resolves or the show fails.
 */
export async function resolveActorIdLabel(
	driver: DataDriver,
	id: string | null | undefined
): Promise<string | null> {
	if (!id) return null;
	if (isMachinePrincipal(id)) return m.common_system();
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
