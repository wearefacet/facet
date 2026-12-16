// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { PageLoad } from './$types';

/**
 * OAuth device approval page load.
 *
 * The page is a client-side flow: the lookup runs when the user presses
 * Continue, never on arrival — even a URL pre-fill waits for the person
 * behind the browser. The load only resolves the `user_code` param so the
 * pre-fill survives SSR: before hydration the client-side page store still
 * holds its placeholder URL, so the component reads the param from the
 * load's resolved URL, the way the consent page reads its authorize query.
 */
export const load: PageLoad = async ({ url }) => {
	return { userCode: url.searchParams.get('user_code') };
};
