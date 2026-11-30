// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Placement for the grid's inline floaters and its portalled pickers.
 *
 * `placeFloater` — the inline panels (the floating editor frame, the cell's
 * failure label). The panels scroll with the grid (the spreadsheet rule;
 * nothing portals), so each one must fit the scroll container's visible box
 * instead of colliding with its edges. The action runs once at mount — the
 * moment the panel takes its natural spot below (and rightward of) its
 * anchor — and flips it before the first paint: upward when the box would
 * cut its bottom and the room above holds the whole panel, right-aligned
 * when the box would cut its right. `open-up` / `open-right` carry the
 * flip; each panel's own stylesheet defines what they mean, targeted
 * through `:global` — the classes never appear in a template.
 *
 * `portalFloater` — the pickers whose list must never clip (the enum
 * listbox, the reference picker's record menu). The action moves the panel
 * to `document.body` — outside the grid's scroll box — and places it once
 * against its anchor in viewport coordinates: below the anchor when the
 * panel fits under it, above when it fits over it, otherwise on the roomier
 * side with the height capped to the space available; horizontally shifted
 * into the viewport. Editors close on grid scroll and window resize (the
 * grid's own contract), so the placement is one-shot — there is no
 * repositioning while the panel is open. Hidden panels (the reference
 * picker toggles a class) re-place when `active` flips true.
 */

/** A cut smaller than this reads as a sliver — not worth the jump. */
const FLIP_OVERFLOW_MIN = 16;

export function placeFloater(node: HTMLElement): void {
	const scroller = node.closest('.grid-scroll');
	if (!scroller) return;
	const nr = node.getBoundingClientRect();
	const sr = scroller.getBoundingClientRect();
	// Cut at the box's bottom: flip above when the room above the anchor
	// (the node's natural top sits just under it) holds the whole panel.
	if (
		nr.bottom - sr.bottom > FLIP_OVERFLOW_MIN &&
		nr.top - sr.top > nr.height + FLIP_OVERFLOW_MIN
	) {
		node.classList.add('open-up');
	}
	// Cut at the box's right: right-align — the panel then grows leftward
	// from the anchor's right edge, which the box already shows.
	if (nr.right - sr.right > FLIP_OVERFLOW_MIN) {
		node.classList.add('open-right');
	}
}

/** Viewport margin the portalled panel keeps from the window edges. */
const VIEWPORT_MARGIN = 8;
/** Gap between the anchor and the panel. */
const ANCHOR_GAP = 4;
/** The smallest usable capped height — below it the panel is unusable. */
const MIN_PANEL_HEIGHT = 120;

export interface PortalFloaterSpec {
	/** The element the panel anchors to. Defaults to the node's original
	 *  parent (the cell editor's shell fills its anchor cell exactly). */
	anchor?: HTMLElement | null;
	/** Whether the panel is showing. A hidden panel places nothing; the
	 *  flip to `true` re-places it (the reference picker's class toggle). */
	active?: boolean;
	/** Copy the anchor's width onto the panel — the reference picker's
	 *  record menu, which in flow spans its field and at body level would
	 *  otherwise stretch to the viewport. */
	matchAnchorWidth?: boolean;
}

export function portalFloater(
	node: HTMLElement,
	spec: PortalFloaterSpec
): {
	update(next: PortalFloaterSpec): void;
	destroy(): void;
} {
	if (typeof document === 'undefined') {
		// SSR — leave the panel in place; the server renders nothing open.
		return { update() {}, destroy() {} };
	}

	const parent = node.parentElement;
	let anchor: HTMLElement | null = spec.anchor ?? parent;
	let active = spec.active ?? true;
	let matchWidth = spec.matchAnchorWidth ?? false;
	let frame: number | null = null;

	function place(): void {
		if (!anchor || !anchor.isConnected) return;
		node.style.margin = '0';
		node.style.position = 'fixed';
		node.style.visibility = 'hidden';
		document.body.appendChild(node);
		const a = anchor.getBoundingClientRect();
		// The width applies before the measurements — the record menu spans
		// its anchor in flow, and the clamp math reads the applied width.
		if (matchWidth) node.style.width = `${a.width}px`;
		const w = node.offsetWidth;
		// Measure at the natural height first — the cap below may shrink it.
		node.style.maxHeight = '';
		const naturalH = node.offsetHeight;
		const vh = window.innerHeight;
		const vw = window.innerWidth;
		const spaceBelow = vh - a.bottom - VIEWPORT_MARGIN;
		const spaceAbove = a.top - VIEWPORT_MARGIN;
		let top: number;
		let maxH: number | null = null;
		if (naturalH <= spaceBelow) {
			top = a.bottom + ANCHOR_GAP;
		} else if (naturalH <= spaceAbove) {
			top = a.top - naturalH - ANCHOR_GAP;
		} else if (spaceBelow >= spaceAbove) {
			top = a.bottom + ANCHOR_GAP;
			maxH = Math.max(spaceBelow, MIN_PANEL_HEIGHT);
		} else {
			maxH = Math.max(spaceAbove, MIN_PANEL_HEIGHT);
			top = Math.max(VIEWPORT_MARGIN, a.top - maxH - ANCHOR_GAP);
		}
		let left = a.left;
		if (left + w > vw - VIEWPORT_MARGIN) left = vw - VIEWPORT_MARGIN - w;
		if (left < VIEWPORT_MARGIN) left = VIEWPORT_MARGIN;
		node.style.top = `${top}px`;
		node.style.left = `${left}px`;
		node.style.zIndex = '60';
		if (maxH != null) node.style.maxHeight = `${maxH}px`;
		node.style.visibility = '';
	}

	function schedule(): void {
		if (!active) return;
		// One frame out: the anchor's geometry and the panel's content are
		// current, and the CSS class that shows the panel has applied.
		if (frame != null) cancelAnimationFrame(frame);
		frame = requestAnimationFrame(place);
	}

	if (active) schedule();

	return {
		update(next: PortalFloaterSpec): void {
			anchor = next.anchor ?? parent;
			const nowActive = next.active ?? true;
			matchWidth = next.matchAnchorWidth ?? matchWidth;
			const wasActive = active;
			active = nowActive;
			// Assign before scheduling — schedule() reads `active`, and the
			// reference picker's first open flips it through this path.
			if (nowActive && !wasActive) schedule();
		},
		destroy(): void {
			if (frame != null) cancelAnimationFrame(frame);
			node.remove();
		}
	};
}
