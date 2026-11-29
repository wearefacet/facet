// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { redirect } from '@sveltejs/kit';
import type { LayoutLoad } from './$types';
import { availableSections, landingRoute } from '$lib/configure/sections.js';

/**
 * Configure shell access gate.
 *
 * Any `/Configure/*` URL renders this shell. Access is per section: each
 * top-level section of the shell has its own key (see
 * `$lib/configure/sections.ts`), and a role may open any section whose key it
 * holds. The shell redirects to `/` only when the role holds **no** section
 * at all; a role with one section (for example an access steward holding
 * `iam.Roles update`) reaches the shell, and every other section is hidden.
 *
 * The load awaits `parent()`, so the root layout load fills the permission
 * store first; the check is therefore correct on the server and in the
 * browser. A typed URL under a section the role lacks is refused by that
 * section's own guard (`$lib/configure/sectionGuards.ts`).
 *
 * `first` is the landing route for a bare `/Configure` visit — the first
 * available section in sidebar order.
 */
export const load: LayoutLoad = async ({ parent }) => {
	await parent();
	const sections = availableSections();
	const first = landingRoute();
	if (!first) throw redirect(307, '/');
	return {
		configureSections: sections.map((section) => section.id),
		configureLanding: first
	};
};
