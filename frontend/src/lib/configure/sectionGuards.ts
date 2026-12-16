// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Per-section route guards for the Configure shell.
 *
 * Each `/Configure/<section>/+layout.ts` calls the matching guard so a typed
 * URL cannot bypass the sidebar's navigation filter: when the role lacks the
 * section's key the request answers `403`. The shell load itself redirects
 * to `/` only when *no* section is available (see `sections.ts`), so a role
 * with one section still reaches the shell.
 *
 * The guard checks the manifest the caller passes from `parent()` data
 * (`data.permissions`) — never the permission store. The store is
 * browser-only: on the server it reads as null, so a store-based check would
 * refuse every full-page load with `403` (F01-N1), and a server-side write
 * would leak one account's manifest into another account's HTML. Reading
 * `data` keeps the check correct on the server and in the browser.
 *
 * This file is separate from `sections.ts` because it imports
 * `@sveltejs/kit`; the pure section table stays importable from a Node test.
 */

import { error } from '@sveltejs/kit';
import type { PermissionManifest } from '$lib/navModel';
import type { ConfigureFeatures } from '$lib/features.svelte.js';
import {
	sectionById,
	sectionAvailableInManifest,
	sectionConfiguredIn,
	type ConfigureSectionId
} from './sections.js';

/**
 * Throws when the caller may not open the section.
 *
 * A section that names an instance feature must find that feature turned on
 * first: an installation that never configured the surface answers `404` —
 * the URL names something this instance does not have, not a role the
 * caller lacks. A configured surface then answers `403` when the manifest
 * lacks the section's key.
 */
export function requireSection(
	id: ConfigureSectionId,
	manifest: PermissionManifest | null | undefined,
	features?: ConfigureFeatures | null
): void {
	const section = sectionById(id);
	if (!section) error(403, 'Forbidden');
	if (!sectionConfiguredIn(section, features)) error(404, 'Not Found');
	if (!sectionAvailableInManifest(manifest, section, features)) error(403, 'Forbidden');
}
