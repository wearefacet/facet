// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { LayoutLoad } from './$types';
import { requireSection } from '$lib/configure/sectionGuards.js';

/**
 * Section guard for /Configure/platform - operator surfaces (settings, indexes, maintenance, artifacts).
 *
 * The shell load only redirects when no section is available, so a typed URL
 * under this section must be refused here when the role lacks its key (see
 * $lib/configure/sections.ts). The parent load fills the permission store.
 */
export const load: LayoutLoad = async ({ parent }) => {
	await parent();
	requireSection('platform');
};
