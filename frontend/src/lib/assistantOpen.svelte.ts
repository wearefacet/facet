// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Assistant open state — one flag drives both assistant surfaces.
 *
 * The builder's floating window (mount on /Builder) and the workspace's
 * window (mount on the live routes, gated on `assistantAccess` from
 * `/Api/iam/me`) both read this flag; it persists in sessionStorage under
 * `facet.assistant.open`, so the assistant stays open as the user moves
 * between the builder and the live app. Configure (own shell) mounts the
 * same workspace surface: floating through the root layout's host, docked
 * through its own shell column. The OAuth consent page (bare page) renders
 * neither surface. Visibility is owned here — the toggles are the only
 * entry points; collapse state lives inside the window shell.
 *
 * Mirrors the pattern of `theme.svelte.ts`: module-level `$state`, getter
 * and setter functions, no `setContext`.
 */

import { writeAssistantCollapsed } from '$lib/components/features/chat/assistantWindowState.js';

const STORAGE_KEY = 'facet.assistant.open';
const STORAGE_KEY_DOCKED = 'facet.assistant.docked';

let open = $state(false);

/**
 * Whether the workspace assistant is docked as a column of the application
 * shell (immediately after the rail) rather than a floating window. The
 * column renders in the live routes' `AppShell` (hosted by the assistant
 * host) or in the Configure layout's own shell. Reactive module state, not
 * a direct storage read: the root layout and the assistant host must agree
 * on this value on the very first client render, or the layout renders a
 * standalone shell and the host a second one around it.
 */
let docked = $state(false);

/** Whether the assistant window should mount. */
export function getAssistantOpen(): boolean {
	return open;
}

/** Whether the assistant should render docked in the shell column. */
export function getAssistantDocked(): boolean {
	return docked;
}

/**
 * Hydrates the open and docked state from sessionStorage. SSR runs without
 * storage; both default to false there and sync on the first client run.
 * Call once from the root layout.
 */
export function initAssistantOpen(): void {
	if (typeof window === 'undefined') return;
	try {
		open = window.sessionStorage.getItem(STORAGE_KEY) === 'true';
		docked = window.sessionStorage.getItem(STORAGE_KEY_DOCKED) === 'true';
	} catch {
		open = false;
		docked = false;
	}
}

/**
 * Sets the docked state and persists it. The dock toggle is the only writer;
 * the in-memory value wins when storage is unavailable.
 */
export function setAssistantDocked(value: boolean): void {
	docked = value;
	if (typeof window === 'undefined') return;
	try {
		window.sessionStorage.setItem(STORAGE_KEY_DOCKED, value ? 'true' : 'false');
	} catch {
		/* storage disabled (private mode) — swallow */
	}
}

/** Flips the docked state and persists it. The toggle also clears the
 * collapsed flag: a floating window restored from a collapsed bar would
 * otherwise reopen as a bare title bar — a dock toggle always returns a
 * full window. */
export function toggleAssistantDocked(): void {
	setAssistantDocked(!docked);
	writeAssistantCollapsed(false);
}

/**
 * Sets the open state and persists it. A failed write (storage disabled in
 * private mode) keeps the in-memory state — the flag survives the session
 * only.
 */
export function setAssistantOpen(value: boolean): void {
	open = value;
	if (typeof window === 'undefined') return;
	try {
		window.sessionStorage.setItem(STORAGE_KEY, value ? 'true' : 'false');
	} catch {
		/* storage disabled (private mode) — swallow */
	}
}

/** Flips the open state and persists it. */
export function toggleAssistantOpen(): void {
	setAssistantOpen(!open);
}
