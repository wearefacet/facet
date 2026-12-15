// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { subscribeDocumentRefresh } from './documentSocket.svelte.js';
import { documentHistoryParams, type ErrorPageKind } from './errorPage.js';

/**
 * Keeps a document live-refresh subscription alive on the global error page.
 *
 * A deleted document's show page renders the `410` error page. The show page
 * then unmounts, and its cleanup removes the live subscription. A later
 * restore has no subscriber to re-run the load, so the page stays on `410`
 * until a manual reload (RESTORE-STUCK-01). This subscription closes that
 * gap: a mutation frame for the id re-runs the failed load, and the restored
 * document replaces the error page.
 *
 * The load cannot re-run through its declared dependency: a load that throws
 * records no dependency, so only `invalidateAll()` re-runs it. The caller
 * passes that call as `refresh`.
 *
 * Returns `undefined` when the page is not a `410` for a document route. The
 * error page then keeps no subscription.
 */
export function subscribeDocumentRestore(input: {
	/** The error page kind (`errorPageKind`). */
	kind: ErrorPageKind;
	/** SvelteKit's route id for the failed page (`page.route.id`). */
	routeId: string | null | undefined;
	/** The failed page's params (`page.params`). */
	params: Record<string, string | undefined>;
	/** Re-runs the failed load (SvelteKit `invalidateAll`). */
	refresh: () => void;
}): (() => void) | undefined {
	if (input.kind !== '410') return undefined;
	// The show and edit routes read one document; the same triple names the
	// document channel and the history route.
	const doc = documentHistoryParams(input.routeId, input.params);
	if (!doc) return undefined;
	return subscribeDocumentRefresh({
		domain: doc.domain,
		docType: doc.doctype,
		docId: doc.id,
		refresh: input.refresh
	});
}
