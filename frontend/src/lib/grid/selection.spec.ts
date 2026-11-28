// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import { createSelection } from './selection.svelte.js';

/**
 * Unit tests for the grid's cell-selection model. Rows are addressed by id
 * (`null` = the new-row draft line); the store clamps columns only — the
 * grid owns the id → visual mapping and the row bounds.
 */

describe('grid selection', () => {
	it('setFocus collapses anchor and focus onto one cell', () => {
		const sel = createSelection();
		sel.setFocus('b', 1, 2);
		expect(sel.focus).toEqual({ rowId: 'b', col: 1 });
		expect(sel.anchor).toEqual({ rowId: 'b', col: 1 });
	});

	it('setFocus clamps the column into the bounds', () => {
		const sel = createSelection();
		sel.setFocus('a', 9, 2);
		expect(sel.focus).toEqual({ rowId: 'a', col: 2 });
		sel.setFocus('a', -3, 2);
		expect(sel.focus).toEqual({ rowId: 'a', col: 0 });
	});

	it('the null row id (the new-row line) round-trips', () => {
		const sel = createSelection();
		sel.setFocus(null, 0, 2);
		expect(sel.focus).toEqual({ rowId: null, col: 0 });
		expect(sel.anchor).toEqual({ rowId: null, col: 0 });
	});

	it('extendTo keeps the anchor on a shift-click', () => {
		const sel = createSelection();
		sel.setFocus('b', 1, 4);
		sel.extendTo('a', 0, 4);
		expect(sel.anchor).toEqual({ rowId: 'b', col: 1 });
		expect(sel.focus).toEqual({ rowId: 'a', col: 0 });
	});

	it('extendTo clamps the focus column', () => {
		const sel = createSelection();
		sel.setFocus('b', 1, 4);
		sel.extendTo('c', 99, 4);
		expect(sel.focus).toEqual({ rowId: 'c', col: 4 });
		expect(sel.anchor).toEqual({ rowId: 'b', col: 1 });
	});

	it('extendTo without an anchor behaves like setFocus', () => {
		const sel = createSelection();
		sel.extendTo('c', 2, 4);
		expect(sel.anchor).toEqual(sel.focus);
		expect(sel.focus).toEqual({ rowId: 'c', col: 2 });
	});

	it('clear drops everything', () => {
		const sel = createSelection();
		sel.setFocus('b', 1, 4);
		sel.extendTo('c', 2, 4);
		sel.clear();
		expect(sel.focus).toBeNull();
		expect(sel.anchor).toBeNull();
	});
});
