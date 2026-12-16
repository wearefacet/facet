// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { redirect } from '@sveltejs/kit';
import type { LayoutLoad } from './$types';

/**
 * Role page load. The role page itself lives at the bare
 * `/Configure/access/roles/{id}`; the former tab children
 * (`/details`, `/members`, `/grants`) retired there. Any URL below the
 * role page that is not the bare path is a legacy deep link — redirect it
 * to the role page so old bookmarks and shared links keep working.
 */
export const load: LayoutLoad = ({ url, params }) => {
	const last = url.pathname.split('/').filter(Boolean).pop();
	if (last !== params.id) {
		throw redirect(307, `/Configure/access/roles/${params.id}`);
	}
	return {};
};
