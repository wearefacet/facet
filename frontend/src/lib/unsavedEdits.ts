// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Registry for surfaces that hold unsaved edits.
 *
 * A surface (a page or an editor component) registers one gate — a function
 * that answers "do I hold unsaved edits?". Several gates can be live at the
 * same time (the role page hosts both the details form and the grants
 * editor), so the registry answers true when ANY live gate holds unsaved
 * edits. Consumers read `hasUnsavedEdits()` before a departure (the
 * document form before in-app navigation), and the shared `beforeunload`
 * handler arms the browser's leave dialog for close and refresh.
 *
 * Registration and removal compare identity, so a late cleanup from an
 * unmounted owner cannot remove a newer owner's gate.
 */

const gates = new Set<() => boolean>();
let listening = false;

/** True when any registered surface holds unsaved edits. */
export function hasUnsavedEdits(): boolean {
	for (const gate of gates) {
		if (gate()) return true;
	}
	return false;
}

/** Register a gate. */
export function setUnsavedEditsGate(isDirty: () => boolean): void {
	gates.add(isDirty);
	syncUnloadGuard();
}

/** Remove a previously registered gate. */
export function clearUnsavedEditsGate(isDirty: () => boolean): void {
	gates.delete(isDirty);
	syncUnloadGuard();
}

function syncUnloadGuard(): void {
	// SSR and node tests have no window — nothing to arm there.
	if (typeof window === 'undefined') return;
	if (gates.size > 0 && !listening) {
		window.addEventListener('beforeunload', onBeforeUnload);
		listening = true;
	} else if (gates.size === 0 && listening) {
		window.removeEventListener('beforeunload', onBeforeUnload);
		listening = false;
	}
}

function onBeforeUnload(event: BeforeUnloadEvent): void {
	if (!hasUnsavedEdits()) return;
	// The browser renders its own leave dialog; the message is not
	// customizable. preventDefault plus the legacy returnValue arms it.
	event.preventDefault();
	event.returnValue = '';
}
