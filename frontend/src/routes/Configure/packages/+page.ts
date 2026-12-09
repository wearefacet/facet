// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { PageLoad } from './$types';
import { buildDriver } from '$lib/doctype/loadDoctypeDef.js';

/**
 * Loads the data driver for the Configure packages page.
 *
 * The page lists `core.InstalledPackage` records straight through the
 * driver (name, version, status, per-row upgrade/uninstall affordances)
 * and fetches the registry catalog itself — no doctype definition or
 * listing surface needed.
 */
export const load: PageLoad = async ({ fetch }) => {
	return { driver: buildDriver(fetch) };
};
