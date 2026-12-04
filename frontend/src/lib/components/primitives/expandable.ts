// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { ActionReturn } from 'svelte/action';

export interface ExpandableOptions {
	/** Whether the fullscreen overlay is open. */
	active: boolean;
	/** Called when the user presses Escape while `active`. */
	onescape: () => void;
}

/**
 * Activation order of the overlays listening for Escape on `document` — the
 * last activation is the topmost overlay. Escape closes only the top: an
 * expanded panel under an open lightbox stays open until the lightbox is
 * gone (two presses, not one). DOM order cannot decide this — every
 * instance listens on `document` in the same phase, so one keypress reaches
 * every active handler.
 */
const escapeStack: symbol[] = [];

/**
 * `use:expandable` — closes a fullscreen overlay on Escape.
 *
 * Listens on `document` only while `active`; the event is stopped so
 * ancestor editors do not also react. Only the topmost active overlay
 * consumes the press (see `escapeStack`). Shared by `Markdown`,
 * `CodeEditor`, and the `Milkdown` lightbox.
 */
export function expandable(node: HTMLElement, options: ExpandableOptions): ActionReturn {
	let active = options.active;
	let onescape = options.onescape;
	const id = Symbol('expandable');

	const onKeyDown = (e: KeyboardEvent) => {
		if (e.key === 'Escape') {
			// A lower overlay stays open — only the topmost consumes the press.
			if (escapeStack[escapeStack.length - 1] !== id) return;
			e.stopPropagation();
			onescape();
		}
	};
	const attach = () => {
		escapeStack.push(id);
		document.addEventListener('keydown', onKeyDown);
	};
	const detach = () => {
		// Remove by value: a lower overlay may deactivate while a higher one
		// is still open, and the top must stay correct.
		const at = escapeStack.lastIndexOf(id);
		if (at !== -1) escapeStack.splice(at, 1);
		document.removeEventListener('keydown', onKeyDown);
	};

	if (active) attach();

	return {
		update(next?: Partial<ExpandableOptions>) {
			if (!next) return;
			if (next.onescape) onescape = next.onescape;
			if (next.active && !active) {
				active = true;
				attach();
			} else if (!next.active && active) {
				active = false;
				detach();
			}
		},
		destroy: detach
	};
}
