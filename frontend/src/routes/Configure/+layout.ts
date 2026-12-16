// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { redirect } from '@sveltejs/kit';
import type { LayoutLoad } from './$types';
import { availableSectionsInManifest, landingRouteInManifest } from '$lib/configure/sections.js';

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
 * The check reads the manifest from `parent()` data (`data.permissions`) —
 * never from the permission store. The manifest travels: root
 * `+layout.server.ts` (server load) → root `+layout.ts` (forwarded in its
 * return) → `parent()`. SvelteKit builds `parent()` data from the ancestor
 * **universal** loads' returns only, so the forwarding line is what carries
 * the server-side manifest here. The store path is not an option: module-level
 * `$state` on the server is shared by concurrent SSR requests, so it reads as
 * null there, and a store-based gate would redirect every full-page load of
 * `/Configure/*` to `/` (F01-N1); a server-side write would leak one
 * account's manifest into another account's HTML. The `data` read keeps the
 * check correct on the server and in the browser, and `invalidateAll()`
 * (role switch, `facet:permissions-update`) re-runs the loads so the
 * snapshot stays fresh. A typed URL under a section the role lacks is
 * refused by that section's own guard (`$lib/configure/sectionGuards.ts`).
 *
 * `configureLanding` is the landing route for a bare `/Configure` visit — the
 * first available section in sidebar order.
 */
export const load: LayoutLoad = async ({ parent }) => {
	const data = await parent();
	const manifest = data.permissions;
	// The instance feature flags: the packages section exists only when the
	// installation configured a registry (`data.packagesEnabled`, forwarded
	// from the root load's `me.packages.enabled`). Fail-closed on absence.
	const features = { packages: data.packagesEnabled === true };
	const sections = availableSectionsInManifest(manifest, features);
	const first = landingRouteInManifest(manifest, features);
	if (!first) throw redirect(307, '/');
	return {
		configureSections: sections.map((section) => section.id),
		configureLanding: first
	};
};
