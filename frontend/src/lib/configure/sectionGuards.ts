// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Per-section route guards for the Configure shell.
 *
 * Each `/Configure/<section>/+layout.ts` calls the matching guard so a typed
 * URL cannot bypass the sidebar's navigation filter: when the active role
 * lacks the section's key the request answers `403`. The shell load itself
 * redirects to `/` only when *no* section is available (see `sections.ts`),
 * so a role with one section still reaches the shell.
 *
 * The guard runs after the parent load, which fills the permission store
 * from the root layout - the same ordering the shell gate uses, so the check
 * is correct on the server and in the browser.
 *
 * This file is separate from `sections.ts` because it imports
 * `@sveltejs/kit`; the pure section table stays importable from a Node test.
 */

import { error } from '@sveltejs/kit';
import { sectionById, sectionAvailable, type ConfigureSectionId } from './sections.js';

/** Throws `403` when the active role lacks the section's key. */
export function requireSection(id: ConfigureSectionId): void {
	const section = sectionById(id);
	if (!section || !sectionAvailable(section)) {
		error(403, 'Forbidden');
	}
}
