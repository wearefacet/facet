// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { LayoutLoad } from './$types';
import { requireSection } from '$lib/configure/sectionGuards.js';

/**
 * Section guard for /Configure/packages - the marketplace packages surface.
 *
 * The shell load only redirects when no section is available, so a typed URL
 * under this section must be refused here when the role lacks its key (see
 * $lib/configure/sections.ts). The guard reads the manifest from the parent
 * load's data (`data.permissions`) — the permission store is browser-only,
 * so a store check would refuse every full-page load (F01-N1).
 *
 * The instance feature rides beside it: an installation with no configured
 * registry (`data.packagesEnabled` false) answers `404` — the whole concern
 * ships inert there, and the backend package routes refuse the same way.
 */
export const load: LayoutLoad = async ({ parent }) => {
	const data = await parent();
	requireSection('packages', data.permissions, { packages: data.packagesEnabled === true });
};
