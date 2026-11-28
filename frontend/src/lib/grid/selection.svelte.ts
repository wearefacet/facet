// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Cell selection for the grid surface — the active cell and the shift-
 * extended anchor, both addressed by row id.
 *
 * The store addresses rows by id (the `null` id names the new-row draft
 * line), not by index: rows are inserted above and below while the grid
 * scrolls, so an index would follow the wrong row. The grid maps ids to
 * visual indices for rendering and keyboard moves — the store owns no
 * order, so it cannot bounds-check rows; it only clamps columns.
 *
 * Everything here is plain data work on `$state` runes — no DOM, no
 * datasource — so the Vitest `server` project covers the model directly.
 */

/** A cell position: a row id (`null` = the new-row draft line) + column. */
export interface CellPos {
	rowId: string | null;
	col: number;
}

/** A normalized (start ≤ end, inclusive) rectangular range in visual space. */
export interface CellRange {
	rowStart: number;
	rowEnd: number;
	colStart: number;
	colEnd: number;
}

export function createSelection() {
	/** The range's fixed end — set on click, kept while extending. */
	let anchor = $state<CellPos | null>(null);
	/** The moving end — the cell arrows move, the cell the caret sits on. */
	let focus = $state<CellPos | null>(null);

	function clampCol(col: number, maxCol: number): number {
		return Math.min(Math.max(0, col), Math.max(0, maxCol));
	}

	const selection = {
		get anchor() {
			return anchor;
		},
		get focus() {
			return focus;
		},

		/** Collapse the selection onto one cell. The column clamps into
		 *  `[0, maxCol]`; the row id is the caller's responsibility — the
		 *  store holds no order, so it cannot bounds-check ids. */
		setFocus(rowId: string | null, col: number, maxCol: number): void {
			const pos: CellPos = { rowId, col: clampCol(col, maxCol) };
			anchor = pos;
			focus = pos;
		},

		/** Point the focus at an explicit cell, keeping the anchor (a
		 *  shift-click or a drag over the target). Without an anchor it
		 *  behaves like `setFocus`. */
		extendTo(rowId: string | null, col: number, maxCol: number): void {
			if (!anchor) {
				selection.setFocus(rowId, col, maxCol);
				return;
			}
			focus = { rowId, col: clampCol(col, maxCol) };
		},

		/** Drop the selection entirely. */
		clear(): void {
			anchor = null;
			focus = null;
		}
	};

	return selection;
}

export type GridSelection = ReturnType<typeof createSelection>;
