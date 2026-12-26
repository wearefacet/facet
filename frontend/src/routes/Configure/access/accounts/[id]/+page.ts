// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { PageLoad } from './$types';
import { buildDriver, resolveDoctype, rethrowLoadError } from '$lib/doctype/loadDoctypeDef.js';
import type { DocumentResponse } from '$lib/datasource/types.js';
import * as m from '$lib/paraglide/messages';

/**
 * Loads one `iam.Account` document for the Configure account detail page.
 *
 * The doctype resolves through the 60s-TTL cached `DoctypeRegistry` — the same
 * snapshot the live `/iam/Account` routes and the accounts listing share. The
 * page renders `AccountDetail` inside the Configure shell, so opening an
 * account from the admin surface never leaves Configure.
 */
export const load: PageLoad = async ({ params, fetch }) => {
	const driver = buildDriver(fetch);
	const { def } = await resolveDoctype('iam', 'Account', fetch);

	let doc: DocumentResponse<Record<string, unknown>>;
	try {
		doc = await driver
			.domain('iam')
			.doctype<Record<string, unknown>>('Account')
			.doc(params.id)
			.show();
	} catch (e) {
		rethrowLoadError(e, m.errors_document_load_failed());
	}

	return { def, doc, driver };
};
