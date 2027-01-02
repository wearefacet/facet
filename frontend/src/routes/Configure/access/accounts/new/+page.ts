// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { PageLoad } from './$types';
import { buildDriver } from '$lib/doctype/loadDoctypeDef.js';

/**
 * Loads the document driver for the custom account create page.
 *
 * The page creates a person account through the standard `iam.Account`
 * collection endpoint and a service account through
 * `POST /Api/iam/service-accounts`. The driver comes from `event.fetch` so
 * the load stays SSR-safe.
 */
export const load: PageLoad = async ({ fetch }) => {
	return { driver: buildDriver(fetch) };
};
