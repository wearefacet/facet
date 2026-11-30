// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { DataSource } from '$lib/datasource/interface.js';
import type { DataDriver } from '$lib/datasource/driver.js';
import type { DoctypeDef } from '$lib/doctype/types.js';
import type { ReferenceClickHandler } from '$lib/template-types.js';
import type { ArtifactGrant } from '$lib/artifacts.js';
import type { SelectedActionsArgs, SortState, ToolbarActionsArgs } from '$lib/table/types.js';
import type { Snippet } from 'svelte';

/**
 * A resolved grid column — the view config's column with its display
 * metadata resolved by the host (label through `resolveColumnLabel`,
 * sortable through the doctype's sortable set). Widths feed the sticky
 * frozen math, so a non-px width falls back to the default.
 */
export interface GridColumn {
	/** Content field key this column reads from. */
	key: string;
	/** Header label text. */
	label: string;
	/** Inline width (e.g. `"300px"`). A missing or non-px width renders at
	 *  the default width and never freezes. */
	width?: string;
	/** Horizontal alignment. Defaults to `"left"`. */
	align?: 'left' | 'right' | 'center';
	/**
	 * Writable column. The grid treats a writable column as editable unless
	 * `false` (the editing affordances land with the editors phase); the
	 * field-level gates (`read_only`/`write_only`/`data` types) still win.
	 */
	editable?: boolean;
	/** Whether the header sorts on click (the host owns the sort state). */
	sortable?: boolean;
}

/** Props accepted by the Grid component. */
export interface GridProps<T> {
	/** Resolved column definitions. */
	columns: GridColumn[];
	/** DataSource used to load rows, aggregates, and counts. */
	datasource: DataSource<T>;
	/** Doctype definition enabling the schema-aware toolbar and typed cells. */
	doctype?: DoctypeDef;
	/** Driver used to resolve `reference` filter comboboxes in the toolbar. */
	driver?: DataDriver;
	/** Active filter map (`field__op` → value) — the toolbar's chips. */
	filters?: Record<string, unknown>;
	/** Called whenever the toolbar changes the active filters. */
	onFilterChange?: (filters: Record<string, unknown>) => void;
	/** Current sort state — the first entry of the view's `grid.sort`. */
	sort?: SortState | null;
	/** Called with the column key when a sortable header is clicked. */
	onSort?: (key: string) => void;
	/** Leading data columns pinned left, after the gutter and checkbox. */
	frozen?: number;
	/** Whether the first column is a checkbox for row selection. */
	selectable?: boolean;
	/** Set of currently checkbox-selected row keys. */
	selected?: Set<string>;
	/** Called with the row key when a checkbox is toggled. */
	onSelect?: (key: string) => void;
	/** Called when the header checkbox is toggled, with the visible row keys
	 *  (the loaded buffer). The host toggles all of them at once. */
	onSelectAll?: (visibleIds: string[]) => void;
	/** Function that returns a stable unique key for a row item. */
	rowKey: (item: T) => string;
	/** Fetch-block size for the continuous scroll — the grid loads the rows
	 *  in blocks of this many items and appends as the user scrolls.
	 *  Defaults to 25. (The table surface keeps it as the page size.) */
	pageSize?: number;
	/** Open the row's peek drawer — Enter, Space, Mod+Enter, or the
	 *  gutter's open button (the hover affordance on the line number). */
	onRowClick?: (item: T) => void;
	/** The create affordance: a sticky "+ New row" bar under the header
	 *  (`config.grid.allow_create`, AND-ed with the viewer's `create`
	 *  grant). Activating it stages a draft row at the top of the buffer;
	 *  a denied create (403) locks the bar off for the session. */
	allowCreate?: boolean;
	/** Click handler forwarded to reference capsules (peek navigation). */
	onReferenceClick?: ReferenceClickHandler;
	/** Snippet receiving the toolbar state (the view-export controls). */
	toolbarActions?: Snippet<[ToolbarActionsArgs<T>]>;
	/**
	 * Bulk-action affordances rendered beside the toolbar's filters when the
	 * checkbox selection is non-empty. The grid only forwards the snippet;
	 * `ListView` owns the bar's content. The grid's cell-range selection
	 * (`selRange`, its own stats chip) is independent and never feeds it.
	 */
	selectedActions?: Snippet<[SelectedActionsArgs<T>]>;
	/**
	 * Wire the collection WebSocket: a loaded row's remote update patches it
	 * in place, a remote delete removes it, and rows created elsewhere raise
	 * the "N new rows · Refresh" chip instead of inserting. Default true;
	 * the stories pass false to keep the fixture offline.
	 */
	live?: boolean;
	/**
	 * localStorage key the grid persists its manual column widths under —
	 * the same per-view record the table keeps (sort, filters, rows-per-page)
	 * and the grid's toolbar filters ride. `null` (default) keeps the widths
	 * purely in-memory.
	 */
	persistKey?: string | null;
	/**
	 * Artifact metadata fetch for `file` cells. Defaults to the cached
	 * `GET /Api/core/artifacts/:id` lookup; stories pass a synthetic one.
	 */
	fetchArtifact?: (id: string) => Promise<ArtifactGrant>;
}
