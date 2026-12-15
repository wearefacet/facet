// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Thin client for the role-template impact endpoint.
//
// Backend: `src/iam/routes.cr` —
//   POST /Api/iam/RoleTemplate/:name/impact
//
// Dry-run impact of a proposed template content on every composed role
// that references it: lines added/removed, visible tags added/removed,
// member count, and whether the change widens the role. No write. The
// caller needs `update iam.RoleTemplate` — the same grant the save
// itself requires, so the editor can always call it before saving.
//
// The write itself goes through the standard document driver (an update
// mutation on the `iam.RoleTemplate` document); only the dry-run needs
// this client.

import { apiFetch } from '$lib/session.svelte';
import { apiErrorMessage } from '$lib/http.js';
import type { VisibleTagsPatch } from '$lib/iam/roleTags.js';
import type { PermissionRaw } from '$lib/components/features/admin/rbacModel.js';
import * as m from '$lib/paraglide/messages';

/** One role entry of the impact response (`RBAC::RoleTemplateImpact`). */
export interface TemplateImpactRole {
	/** Role document id (`iam.Roles.<name>`). */
	role: string;
	/** Live accounts holding the role. */
	members: number;
	lines_added: PermissionRaw[];
	lines_removed: PermissionRaw[];
	/** Per-key tag additions, rendered `key:tag` by the backend. */
	tags_added: string[];
	tags_removed: string[];
	/** True when the change grants something the role does not hold today. */
	widens: boolean;
}

export interface TemplateImpact {
	template: string;
	roles: TemplateImpactRole[];
}

type FetchFn = typeof fetch;

export async function fetchTemplateImpact(
	name: string,
	content: { permissions: unknown[]; visible_tags?: VisibleTagsPatch },
	fetchFn?: FetchFn
): Promise<TemplateImpact> {
	const res = await apiFetch(
		`/Api/iam/RoleTemplate/${encodeURIComponent(name)}/impact`,
		{
			method: 'POST',
			headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
			body: JSON.stringify({
				permissions: content.permissions,
				visible_tags: content.visible_tags ?? {}
			})
		},
		{ fetch: fetchFn }
	);
	if (!res.ok) throw await apiErrorMessage(res, m.errors_template_impact());
	return (await res.json()) as TemplateImpact;
}
