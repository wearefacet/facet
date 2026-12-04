// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * `use:portalOverlay` — portal the shared fullscreen overlay shell
 * (`.fullscreen-overlay` / `.fullscreen-panel` from `shared.css`) to
 * `document.body`.
 *
 * The shell is `position: fixed` at the dialog z-tiers (100/101), but a
 * fixed element still paints inside its nearest ancestor stacking
 * context. Surfaces the shell opens from carry such ancestors — the
 * document show page pins the comment sidecar rail with `position:
 * sticky`, the peek drawer's body sets `container-type` — so a root-level
 * floating surface (the assistant window, `z-index: 6`) paints above the
 * panel whatever the panel's z-index says. Moving the node to the body
 * root takes it out of every ancestor stacking context, so its z-index
 * always compares at the root — the tier the overlay map promises.
 *
 * `active` toggles the move: `true` portals the node to the body, `false`
 * restores it to the spot Svelte gave it. The expandable roots — the
 * `Markdown` and `CodeEditor` panels — flip one persistent node between
 * flow and overlay and pass the bound `expanded` flag; nodes that mount
 * inside a fresh `{#if}` block (the lightbox, the scrims) pass no
 * argument and start portalled. While portalled, scoped styles keep
 * working (the scope class stays on the node) and the fixed geometry
 * stays viewport-anchored.
 */
export function portalOverlay(
	node: HTMLElement,
	active = true
): { update(next: boolean): void; destroy(): void } {
	if (typeof document === 'undefined') {
		// SSR — nothing to move; the server renders no open overlay.
		return { update() {}, destroy() {} };
	}

	const parent = node.parentElement;
	const sibling = node.nextSibling;

	function move(): void {
		document.body.appendChild(node);
	}

	function restore(): void {
		if (!parent) return;
		// The original anchor may itself have been rebuilt while the node
		// was away — fall back to appending when the sibling moved on.
		if (sibling && sibling.parentNode === parent) parent.insertBefore(node, sibling);
		else parent.appendChild(node);
	}

	if (active) move();

	return {
		update(next: boolean): void {
			if (next === active) return;
			active = next;
			if (active) move();
			else restore();
		},
		destroy(): void {
			// A teardown of the node's own block removes it wherever it
			// lives; when the host component unmounts while portalled, this
			// does it instead. remove() is a no-op once already detached.
			node.remove();
		}
	};
}
