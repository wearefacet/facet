// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Placement for the grid's portalled panels.
 *
 * `portalFloater` — every panel that must never clip against the grid's
 * scroll box: the enum listbox, the reference picker's record menu, the
 * money input's currency menu, the cell's failure label, and the floating
 * editor frames (the `longtext` and the datetime-family editors). The
 * action moves the panel to `document.body` — outside the grid's scroll
 * box — and places it once against its anchor in viewport coordinates. A
 * drop panel (a menu, a list, the failure label) sits below the anchor
 * when the panel fits under it, above when it fits over it, otherwise on
 * the roomier side with the height capped to the space available. A cover
 * panel (an editor frame) sits on the anchor's top-left — it replaces the
 * cell — and flips to growing upward from the anchor's bottom when the
 * viewport has no room below. Both shift into the viewport horizontally.
 * Editors close on grid scroll and window resize (the grid's own
 * contract), so the placement is one-shot — there is no repositioning
 * while the panel is open. Hidden panels (the reference picker toggles a
 * class) re-place when `active` flips true.
 */

/** Viewport margin the portalled panel keeps from the window edges. */
const VIEWPORT_MARGIN = 8;
/** Gap between the anchor and a drop panel. */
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
	/** Cover the anchor instead of dropping beside it — the editor frame's
	 *  placement: the panel's top-left sits on the anchor's top-left (it
	 *  replaces the cell), so it grows from the anchor's top, flips back
	 *  from the anchor's bottom, and no anchor gap applies. */
	cover?: boolean;
	/** Place synchronously at mount instead of one frame out — the editor
	 *  frame: its inputs take the focus during mount, and a focused element
	 *  poking past the scroller's bottom would scroll the grid and trip the
	 *  close-on-scroll contract before the deferred placement landed. */
	immediate?: boolean;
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
	let cover = spec.cover ?? false;
	let immediate = spec.immediate ?? false;
	let frame: number | null = null;

	function place(): void {
		if (!anchor || !anchor.isConnected) return;
		node.style.margin = '0';
		node.style.position = 'fixed';
		// A host whose stylesheet stretches the panel with an inset (the
		// editor frame's `inset: auto 0 auto 0`) would fight the fixed
		// coordinates — the inline pair takes the far edges back.
		node.style.right = 'auto';
		node.style.bottom = 'auto';
		node.style.visibility = 'hidden';
		const refocus = moveKeepingFocus();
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
		// A drop grows from the anchor's bottom edge and flips back from its
		// top; a cover panel grows from the anchor's top edge (it replaces
		// the cell) and flips back from its bottom.
		const gap = cover ? 0 : ANCHOR_GAP;
		const belowFrom = cover ? a.top : a.bottom;
		const aboveFrom = cover ? a.bottom : a.top;
		const spaceBelow = vh - belowFrom - VIEWPORT_MARGIN;
		const spaceAbove = aboveFrom - VIEWPORT_MARGIN;
		let top: number;
		let maxH: number | null = null;
		if (naturalH <= spaceBelow) {
			top = belowFrom + gap;
		} else if (naturalH <= spaceAbove) {
			top = aboveFrom - naturalH - gap;
		} else if (spaceBelow >= spaceAbove) {
			top = belowFrom + gap;
			maxH = Math.max(spaceBelow, MIN_PANEL_HEIGHT);
		} else {
			maxH = Math.max(spaceAbove, MIN_PANEL_HEIGHT);
			top = Math.max(VIEWPORT_MARGIN, aboveFrom - maxH - gap);
		}
		let left = a.left;
		if (left + w > vw - VIEWPORT_MARGIN) left = vw - VIEWPORT_MARGIN - w;
		if (left < VIEWPORT_MARGIN) left = VIEWPORT_MARGIN;
		node.style.top = `${top}px`;
		node.style.left = `${left}px`;
		node.style.zIndex = '60';
		if (maxH != null) node.style.maxHeight = `${maxH}px`;
		node.style.visibility = '';
		// The focus comes back only once the panel renders again — focus()
		// refuses a `visibility: hidden` element.
		refocus?.();
	}

	/** Move the panel to the document body without dropping the focus a
	 *  freshly mounted editor already set — reparenting blurs the active
	 *  element, and the seeded draft would lose the keystrokes that
	 *  follow. Returns the focus-and-selection restore, to run once the
	 *  panel renders again (a hidden element takes no focus), or `null`
	 *  when nothing inside held the focus. */
	function moveKeepingFocus(): (() => void) | null {
		const activeEl = document.activeElement;
		if (!(activeEl instanceof HTMLElement) || !node.contains(activeEl)) {
			document.body.appendChild(node);
			return null;
		}
		const field =
			activeEl instanceof HTMLInputElement || activeEl instanceof HTMLTextAreaElement
				? activeEl
				: null;
		const sel = field ? { field, start: field.selectionStart, end: field.selectionEnd } : null;
		document.body.appendChild(node);
		if (document.activeElement === activeEl) return null;
		return () => {
			activeEl.focus({ preventScroll: true });
			if (sel && sel.start != null && sel.end != null) {
				sel.field.setSelectionRange(sel.start, sel.end);
			}
		};
	}

	function schedule(): void {
		if (!active) return;
		// One frame out: the anchor's geometry and the panel's content are
		// current, and the CSS class that shows the panel has applied.
		if (frame != null) cancelAnimationFrame(frame);
		frame = requestAnimationFrame(place);
	}

	if (active) {
		// The immediate placement beats the child mount: the editor's inputs
		// take the focus right after this action runs, and a focused element
		// poking past the scroller's bottom would scroll the grid and trip
		// the close-on-scroll contract before the deferred placement landed.
		// The first pass measures an empty shell; the frame-out re-place
		// measures the mounted content.
		if (immediate) {
			place();
			schedule();
		} else {
			schedule();
		}
	}

	return {
		update(next: PortalFloaterSpec): void {
			anchor = next.anchor ?? parent;
			const nowActive = next.active ?? true;
			matchWidth = next.matchAnchorWidth ?? matchWidth;
			cover = next.cover ?? cover;
			immediate = next.immediate ?? immediate;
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
