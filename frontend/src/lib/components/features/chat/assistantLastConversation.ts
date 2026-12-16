// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Assistant session memory — the last selected conversation per surface
 * context, in module state.
 *
 * The docked assistant unmounts on every shell change: the live routes host
 * the docked column in `AppShell` (through `AssistantHost`), Configure in
 * its own layout. `ChatPanel`'s selected conversation is component state,
 * so each unmount reset the panel to the welcome screen — the assistant
 * forgot the open conversation on a live ↔ Configure round trip. Module
 * state survives the unmount, so the remounted panel re-opens the
 * conversation the user was reading.
 *
 * The memory is keyed by the surface context (`{kind: 'workspace',
 * created_by}` / `{kind: 'domain-builder', draft_domain}`), so the
 * workspace conversation restores on both shells and the builder keeps one
 * slot per draft. `ChatPanel` writes on every selection (and on `+ New`,
 * which forgets — an intentional welcome stays welcome).
 *
 * Deliberately not `sessionStorage`: a reload intentionally returns to the
 * welcome screen — the window chrome persists, the thread does not.
 */

/** The stored conversation id per context signature. Module state — it
 * outlives every panel mount but dies with the page. */
const lastConversation = new Map<string, string>();

/** Stable store key for a surface context — sorted entries, so two hosts
 * that build the same context object in different key order share one
 * slot. */
export function assistantContextSignature(context: Record<string, unknown>): string {
	const entries = Object.entries(context)
		.filter(([, value]) => value !== undefined)
		.map(([key, value]) => [key, String(value)] as const)
		.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
	return JSON.stringify(entries);
}

/** Reads the last selected conversation id of a context, or `null`. */
export function readAssistantLastConversation(context: Record<string, unknown>): string | null {
	return lastConversation.get(assistantContextSignature(context)) ?? null;
}

/** Records the last selected conversation id of a context; `null` forgets
 * it — the panel's welcome state is a deliberate state too. */
export function writeAssistantLastConversation(
	context: Record<string, unknown>,
	conversationId: string | null
): void {
	const key = assistantContextSignature(context);
	if (conversationId) lastConversation.set(key, conversationId);
	else lastConversation.delete(key);
}
