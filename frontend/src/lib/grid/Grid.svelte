<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<!--
	The grid listing surface (`surface: grid`) — the listing as a spreadsheet.

	One row per document, one column per field, no free cells. The component
	mirrors the `Table`'s data machinery (toolbar, capped count, schema-aware
	and adds the spreadsheet layer: an active cell with a shift-
	extendable range, keyboard navigation, TSV copy, and sticky frozen
	columns.

	The buffer behaves like a spreadsheet page, not a query result. It loads
	in blocks behind a continuous scroll and merges everything by id: the
	visible order is local (R1) — it rebuilds only on an explicit request
	(a sort, a filter, a manual refresh) — so a create or an edit never
	reorders or removes a row on screen (R2–R4). A row created here lands at
	the top, under the ghost create row; a row updated elsewhere is
	patched in place; rows created by other actors raise a refresh chip
	instead of inserting. A socket reconnect re-fetches page 1 in place (no
	scroll reset, no reorder); the client heartbeat keeps the socket alive
	through idle periods so the reconnect path only runs on a real drop.

	Editing: a writable column over a writable field, under the viewer's
	`update` grant, opens the per-type cell editor — Enter / F2 / double-click
	on the value, a typed char replaces it. Booleans flip in place with no
	edit mode. Writes go through the per-row write queue (one PATCH per row,
	cap 4) with a session undo stack (⌘Z). A rejected cell keeps the typed
	text under a local error state — Esc reverts; a 403 reverts, toasts, and
	locks the row read-only for the session. An open editor commits and
	closes when the grid scrolls or the window resizes.
-->

<script lang="ts" generics="T">
	import { tick, untrack } from 'svelte';
	import * as m from '$lib/paraglide/messages';
	import { Checkbox } from 'bits-ui';
	import { Maximize2 } from '@lucide/svelte';
	import Capsule from '$lib/components/primitives/data/Capsule.svelte';
	import FieldValue from '$lib/components/primitives/data/FieldValue.svelte';
	import TableToolbar from '$lib/table/TableToolbar.svelte';
	import type { FieldDef } from '$lib/doctype/types.js';
	import { humanize } from '$lib/doctype/types.js';
	import {
		parentColumnFieldDef,
		parentFieldDef,
		SYSTEM_ACTOR_FIELD_DEFS
	} from '$lib/doctype/filters.js';
	import { isMachinePrincipal } from '$lib/components/primitives/surfaces/actorLabel.js';
	import { hashColor } from '$lib/utils/color.js';
	import { errorMessage } from '$lib/datasource/bannerError.js';
	import { isTypingTarget } from '$lib/shortcuts.svelte';
	import { copyText } from '$lib/clipboard.js';
	import { toast } from '$lib/toast.svelte.js';
	import { can } from '$lib/permissions.svelte';
	import { displayTimezone } from '$lib/settings.svelte';
	import { DataSourceError } from '$lib/datasource/types.js';
	import type { DocumentResponse } from '$lib/datasource/types.js';
	import { isCollectionEvent } from '$lib/listSocket.svelte.js';
	import {
		ensureWebSocketConnected,
		onWebSocketReconnect,
		subscribeToDocument,
		type WsDocumentEvent
	} from '$lib/websocket.svelte.js';
	import { createSelection, type CellRange } from './selection.svelte.js';
	import { resolveArtifact } from '$lib/artifacts.js';
	import { cellCopyText, parseTSV, serializeTSV } from './clipboard.js';
	import { createWriteQueue } from './writeQueue.js';
	import { valueEquals, coercePaste } from './coerce.js';
	import { encodeLosslessIntFields } from '$lib/datasource/losslessJson.js';
	import { WRITABLE_FIELD_TYPES } from './fieldTypes.js';
	import {
		missingRequired,
		newRowBody,
		newRowDefaults,
		newRowFields,
		draftDirty
	} from './newRow.js';
	import { portalFloater } from './floatPlacement.js';
	import { rowMatchesFilters } from './filterMatch.js';
	import { resolveParentRel } from '$lib/doctype/parentLink.js';
	import { DoctypeRegistry } from '$lib/datasource/DoctypeRegistry.js';
	import { renderValidationError } from '$lib/datasource/validationMessages.js';
	import { loadViewState, updateViewState } from '$lib/collectionView/viewState.js';
	import CellEditor from './editors/CellEditor.svelte';
	import type { CommitMove } from './editors/types.js';
	import type { GridColumn, GridProps } from './types.js';

	let {
		columns: viewColumns,
		datasource,
		doctype = undefined,
		driver = undefined,
		filters = {},
		onFilterChange = undefined,
		sort = null,
		onSort = undefined,
		frozen = 0,
		selectable = false,
		selected = undefined,
		onSelect = undefined,
		onSelectAll = undefined,
		rowKey,
		pageSize = 25,
		onRowClick = undefined,
		onReferenceClick = undefined,
		toolbarActions = undefined,
		selectedActions = undefined,
		allowCreate = false,
		live = true,
		persistKey = null,
		fetchArtifact
	}: GridProps<T> = $props();

	// ── The rendered column set ──────────────────────────────────────
	//
	// An owned-child doctype always carries the system parent column: the
	// ghost row's create must name a parent (the flat create answers 422
	// without one), and a child's listing always shows its owner — the same
	// rule the fallback listing applies. The column appends last when the
	// view config omits it, so every authored index stays put.
	const columns = $derived.by<GridColumn[]>(() => {
		const parent = doctype ? parentColumnFieldDef(doctype) : undefined;
		if (!parent || viewColumns.some((col) => col.key === parent.key)) return viewColumns;
		return [
			...viewColumns,
			{ key: parent.key, label: parent.title ?? parent.key, sortable: false }
		];
	});

	// ── Layout math — sticky frozen columns ──────────────────────────────

	/** Default column width when the config carries no px width. */
	const DEFAULT_COL_WIDTH = 160;
	/** The resize clamps — a header stays readable, a drag stays sane. */
	const MIN_COL_WIDTH = 80;
	const MAX_COL_WIDTH = 500;
	/** Gutter (#) and checkbox column widths, in render order. */
	const GUTTER_WIDTH = 48;
	const CHECKBOX_WIDTH = 40;
	/** Row height — one density, no config (the design's 40px). */
	const ROW_HEIGHT = 40;
	/** Sticky stack height: the header row. */
	const HEADER_HEIGHT = 38;
	/** Rows rendered above and below the viewport slice. */
	const OVERSCAN = 8;
	/** The created row's highlight window (R3 — "highlight it briefly"). */
	const CREATED_FLASH_MS = 1600;
	/** Scroll position past which the back-to-top affordance shows. */
	const BACK_TOP_THRESHOLD = 240;

	/** Parse a column's px width; a non-px width renders at the default and
	 *  never freezes (the sticky offsets need concrete pixels). */
	function colWidth(col: GridColumn): number {
		const match = col.width?.match(/^(\d+(?:\.\d+)?)px$/);
		return match ? Number(match[1]) : DEFAULT_COL_WIDTH;
	}

	/** Manual widths from drag-resize, keyed by column key. An override wins
	 *  over the configured width; the map rides the per-view localStorage
	 *  record when `persistKey` is set (seeded below, saved on drag end). */
	let widthOverrides: Record<string, number> = $state({});

	const colWidths = $derived(columns.map((col) => widthOverrides[col.key] ?? colWidth(col)));

	/** Sticky left offset per data column — `null` when the column scrolls. */
	const frozenLefts = $derived.by<(number | null)[]>(() => {
		const cap = Math.min(Math.max(0, frozen), columns.length);
		let left = GUTTER_WIDTH + (selectable ? CHECKBOX_WIDTH : 0);
		return columns.map((_, i) => {
			if (i >= cap) return null;
			const offset = left;
			left += colWidths[i];
			return offset;
		});
	});

	/** Which rendered cell is the rightmost sticky one — it carries the
	 *  frozen-edge shadow. */
	const lastSticky = $derived(
		Math.min(Math.max(0, frozen), columns.length) > 0 ? 'col' : selectable ? 'check' : 'gutter'
	);

	const gridTemplate = $derived(
		[
			`${GUTTER_WIDTH}px`,
			...(selectable ? [`${CHECKBOX_WIDTH}px`] : []),
			...colWidths.map((w) => `${w}px`)
		].join(' ')
	);

	// ── Column resize ────────────────────────────────────────────────────
	//
	// A drag handle on each header cell's right edge. The live width rides
	// `widthOverrides`; on drag end the map is pruned to the current columns
	// and written to the per-view localStorage record. Pointer-only, like
	// every resize handle in the app (the assistant window, the chat rail).

	/** The live drag: the column key, the pointer's start X, the width at
	 *  pointerdown. `null` when no drag runs. */
	let resizing: { key: string; startX: number; startWidth: number } | null = $state(null);

	// Seed the manual widths from the per-view record on mount and on a key
	// change. Reads only `persistKey`, writes unconditionally — the workflow's
	// equality-guard rule. Stored widths re-clamp in case the limits moved
	// since the drag that saved them.
	$effect(() => {
		if (persistKey === null) return;
		const stored = loadViewState(persistKey)?.colWidths;
		const next: Record<string, number> = {};
		if (stored) {
			for (const [key, width] of Object.entries(stored)) {
				next[key] = Math.min(MAX_COL_WIDTH, Math.max(MIN_COL_WIDTH, width));
			}
		}
		widthOverrides = next;
	});

	function startResize(e: PointerEvent, key: string, startWidth: number): void {
		if (e.button !== 0) return;
		e.preventDefault();
		e.stopPropagation();
		resizing = { key, startX: e.clientX, startWidth };
		// A synthetic test pointer is not an active pointer — capture throws.
		// The drag still runs through the handle's own move/up listeners.
		try {
			(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		} catch {
			/* capture unavailable — the handle's listeners carry the drag */
		}
	}

	function moveResize(e: PointerEvent): void {
		const drag = resizing;
		if (!drag) return;
		const width = Math.min(
			MAX_COL_WIDTH,
			Math.max(MIN_COL_WIDTH, drag.startWidth + (e.clientX - drag.startX))
		);
		widthOverrides = { ...widthOverrides, [drag.key]: width };
	}

	function endResize(e: PointerEvent): void {
		if (!resizing) return;
		try {
			(e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
		} catch {
			/* the capture may already be gone */
		}
		resizing = null;
		persistWidths();
	}

	/** Write the manual widths back — pruned to the current columns so a
	 *  dropped column's stale entry does not linger in the record. */
	function persistWidths(): void {
		if (persistKey === null) return;
		const pruned: Record<string, number> = {};
		for (const col of columns) {
			const width = widthOverrides[col.key];
			if (width !== undefined) pruned[col.key] = width;
		}
		updateViewState(persistKey, { colWidths: pruned });
	}

	// ── The row buffer — the R1/R2 order rule ────────────────────────────
	//
	// `rows` is the ordered, id-deduplicated buffer the grid renders. The
	// server order applies only when the buffer is (re)built: on mount, on a
	// sort or filter change, on a manual refresh. Every later arrival — the
	// next block, a WebSocket frame, this session's own creates — merges by
	// id: a known id updates in place (the row keeps its position), an id
	// arriving again is skipped, a server-deleted id is removed.

	let rows: T[] = $state([]);
	// svelte-ignore state_referenced_locally — seed-only: the toolbar owns
	// the map afterwards; the prop is the starting point, not a live sync.
	let activeFilters: Record<string, unknown> = $state(filters);
	/** Server rows consumed so far — independent of `rows.length`, which the
	 *  local inserts (created rows at the top) shift. Always a multiple of
	 *  the block size until the short final block. */
	let serverOffset = 0;
	/** The filtered total from the first block (offset 0) — capped at 1000
	 *  (`totalCapped` marks the cap; the footer renders an open range). */
	let totalRows: number | undefined = $state(undefined);
	let totalCapped = $state(false);
	/** True when the tail block landed — the sentinel stops asking. */
	let allLoaded = $state(false);
	let loading = $state(false);
	let loadingMore = $state(false);
	let error: string | undefined = $state(undefined);

	const rowIndex = $derived.by(() => {
		const map = new Map<string, number>();
		rows.forEach((row, i) => map.set(rowKey(row), i));
		return map;
	});

	/** Fold one list item onto the row shape — the Table's flatten. */
	function flattenListItem(item: {
		data: T;
		meta: {
			id: string;
			created_at: string;
			updated_at: string;
			created_by?: string | null;
			last_updated_by?: string | null;
			parent_id?: string;
		};
	}): T {
		return {
			id: item.meta.id,
			created_at: item.meta.created_at,
			updated_at: item.meta.updated_at,
			created_by: item.meta.created_by ?? null,
			last_updated_by: item.meta.last_updated_by ?? null,
			...(item.meta.parent_id ? { parent_id: item.meta.parent_id } : {}),
			...item.data
		} as T;
	}

	/** Fold one document response onto the row shape (the WS patch path). */
	function flattenDocument(saved: DocumentResponse<T>): T {
		return {
			id: saved.meta.id,
			created_at: saved.meta.created_at,
			updated_at: saved.meta.updated_at,
			created_by: saved.meta.created_by ?? null,
			last_updated_by: saved.meta.last_updated_by ?? null,
			...(saved.meta.parent_id ? { parent_id: saved.meta.parent_id } : {}),
			...saved.data
		} as T;
	}

	/** A rebuild clears the buffer and scrolls to the top (R1). */
	async function rebuild(): Promise<void> {
		loading = true;
		error = undefined;
		loadingMore = false;
		allLoaded = false;
		staleCount = 0;
		filteredIds = new Set();
		try {
			// The datasource identity is deliberately untracked: the host
			// re-wraps it on every collection WebSocket frame (the pager
			// surfaces' refresh seam), and a rebuild here would re-sort the
			// buffer — the reorder this surface forbids. The grid takes the
			// frames itself through its own subscription.
			const result = await untrack(() => datasource).list({
				page: 1,
				items: pageSize,
				sort: buildSortParam(),
				filters: buildFilters()
			});
			const block = result.data.map(flattenListItem);
			rows = block;
			serverOffset = block.length;
			totalRows = result.meta.count;
			totalCapped = result.meta.more;
			allLoaded = !result.meta.more && block.length >= result.meta.count;
			// A rebuild never clobbers a cell in flight or under a local
			// error: the pending values re-apply on top of the refreshed
			// rows, and the open editor stays open (its draft is its own).
			reapplyPending();
			scrollTop = 0;
			if (scrollEl) scrollEl.scrollTop = 0;
		} catch (e) {
			error = errorMessage(e, m.table_load_failed());
			rows = [];
			serverOffset = 0;
			totalRows = 0;
			totalCapped = false;
			allLoaded = true;
		} finally {
			loading = false;
		}
	}

	/** Guards a reconnect resync against overlapping runs. */
	let resyncing = false;

	/** A reconnect (no replay while disconnected) re-fetches page 1 and
	 *  swaps the rows in place — no scroll reset, no reorder. The buffer
	 *  keeps a row the fresh page no longer carries; a new row raises the
	 *  chip instead of inserting (R2). */
	async function resync(): Promise<void> {
		if (resyncing) return;
		resyncing = true;
		try {
			const result = await untrack(() => datasource).list({
				page: 1,
				items: pageSize,
				sort: buildSortParam(),
				filters: buildFilters()
			});
			const fresh = new Map(result.data.map(flattenListItem).map((row) => [rowKey(row), row]));
			const merged = rows.map((row) => {
				const id = rowKey(row);
				const next = fresh.get(id);
				fresh.delete(id);
				return next ?? row;
			});
			// Whatever remains was not in the buffer — a foreign create (R2).
			rows = merged;
			totalRows = result.meta.count;
			totalCapped = result.meta.more;
			if (fresh.size > 0) staleCount += fresh.size;
			reapplyPending();
		} catch {
			// A failed resync leaves the buffer as it is — the chip stays.
		} finally {
			resyncing = false;
		}
	}

	/** Fetch the block after the consumed offset and merge it by id (R2). */
	async function loadNextBlock(): Promise<void> {
		if (loadingMore || allLoaded || loading) return;
		loadingMore = true;
		try {
			const result = await untrack(() => datasource).list({
				page: Math.floor(serverOffset / pageSize) + 1,
				items: pageSize,
				sort: buildSortParam(),
				filters: buildFilters()
			});
			const block = result.data.map(flattenListItem);
			const seen = new Set(rows.map((row) => rowKey(row)));
			const fresh = block.filter((row) => !seen.has(rowKey(row)));
			rows = [...rows, ...fresh];
			serverOffset += block.length;
			// The tail: an uncapped count is offset-relative — the rows still
			// matching from this block's start. A block that consumed it all
			// (or came back short) ends the scroll.
			if (!result.meta.more && result.meta.count <= block.length) allLoaded = true;
		} catch (e) {
			error = errorMessage(e, m.table_load_failed());
		} finally {
			loadingMore = false;
		}
	}

	// Reload on mount and whenever the sort or the filters change — the
	// R1 rebuild triggers. The builders read both signals synchronously, so
	// the effect tracks them without bare reference reads.
	$effect(() => {
		buildSortParam();
		buildFilters();
		void rebuild();
	});

	// ── The create affordance's grant chain (`allow_create`) ───────────

	/** The qualified doctype id the `create` grant reads. */
	const qualifiedName = $derived(doctype ? `${doctype.domain}.${doctype.doctype}` : '');

	/** A 403 on a create locks the ghost row off for the session — the
	 *  row-403 contract (revert, toast, lock). */
	let createLocked = $state(false);

	/** The ghost row's grant chain: the view opts in, the schema is
	 *  loaded, the viewer holds the flat `create` grant, and no 403 locked
	 *  it off. The scroll layout below reads it for the flow offset. */
	const canCreateRow = $derived(
		allowCreate && doctype !== undefined && !createLocked && can(qualifiedName, 'create')
	);

	/** The draft is staged — it fills the always-rendered ghost row until
	 *  the create lands or Esc drops it. */
	let draftActive = $state(false);

	// ── Continuous scroll — the sentinel and the window slice ────────────

	let scrollEl: HTMLElement | null = $state(null);
	let viewportH = $state(0);
	let scrollTop = $state(0);
	let sentinelEl = $state<HTMLElement | null>(null);

	/** Flow height above the buffer: the sticky header and the ghost create
	 *  row (always rendered when create is allowed) — row r's flow offset is
	 *  this plus r × ROW_HEIGHT. */
	const flowTop = $derived(HEADER_HEIGHT + (canCreateRow ? ROW_HEIGHT : 0));

	const startIdx = $derived.by(() => {
		const first = Math.floor((scrollTop - flowTop) / ROW_HEIGHT) - OVERSCAN;
		return Math.max(0, Math.min(rows.length, first));
	});

	const endIdx = $derived.by(() => {
		const last = Math.ceil((scrollTop + viewportH - flowTop) / ROW_HEIGHT) + OVERSCAN;
		return Math.max(startIdx, Math.min(rows.length, last));
	});

	const showBackTop = $derived(scrollTop > BACK_TOP_THRESHOLD);

	function handleScroll(): void {
		const el = scrollEl;
		if (!el) return;
		scrollTop = el.scrollTop;
		// Decision 3 — an open editor commits and closes on grid scroll (its
		// portalled panels are placed in viewport coordinates; a detached
		// panel would lie about its anchor).
		if (editing) editorApi?.commitFromOutside();
	}

	/** Keep one buffer row inside the sticky stack's visible band. */
	function ensureRowVisible(r: number): void {
		const el = scrollEl;
		if (!el || r < 0) return;
		const top = flowTop + r * ROW_HEIGHT;
		if (top - flowTop < el.scrollTop) {
			el.scrollTop = Math.max(0, top - flowTop);
		} else if (top + ROW_HEIGHT > el.scrollTop + el.clientHeight) {
			el.scrollTop = top + ROW_HEIGHT - el.clientHeight;
		}
	}

	function backToTop(): void {
		if (scrollEl) scrollEl.scrollTo({ top: 0, behavior: 'smooth' });
	}

	// The sentinel asks for the next block before the user reaches the end.
	$effect(() => {
		if (!sentinelEl || !scrollEl || allLoaded || loading || error) return;
		const io = new IntersectionObserver(
			(entries) => {
				if (entries.some((entry) => entry.isIntersecting)) void loadNextBlock();
			},
			{ root: scrollEl, rootMargin: '480px 0px' }
		);
		io.observe(sentinelEl);
		return () => io.disconnect();
	});

	function isEmpty(v: unknown): boolean {
		return v === '' || v == null || (typeof v === 'number' && Number.isNaN(v));
	}

	/** Compact the active filter map to only values worth sending. */
	function buildFilters(): Record<string, unknown> | undefined {
		const out: Record<string, unknown> = {};
		for (const [k, v] of Object.entries(activeFilters)) {
			if (!isEmpty(v)) out[k] = v;
		}
		return Object.keys(out).length > 0 ? out : undefined;
	}

	function buildSortParam(): string[] | undefined {
		return sort ? [`${sort.desc ? '-' : ''}${sort.key}`] : undefined;
	}

	function handleFilterChange(next: Record<string, unknown>) {
		activeFilters = next;
		onFilterChange?.(next);
	}

	function handleSort(key: string) {
		if (!onSort) return;
		onSort(key);
	}

	// ── Live rows — the collection WebSocket (R2's remote side) ──────────

	/** Rows created elsewhere since the last rebuild — the refresh chip. */
	let staleCount = $state(0);
	let wsTimer: ReturnType<typeof setTimeout> | null = null;
	const wsRefreshIds = new Set<string>();

	$effect(() => {
		if (!live || !doctype || typeof window === 'undefined') return;
		const domain = doctype.domain;
		const docType = doctype.doctype;
		ensureWebSocketConnected();
		// The shared client dispatches every frame to every listener — the
		// filter is ours (the same contract the list route's refresh uses).
		const offEvents = subscribeToDocument(`/${domain}/${docType}`, (event) => {
			if (!isCollectionEvent(event, domain, docType)) return;
			handleRowEvent(event);
		});
		// Delivery is at-most-once with no replay — a real gap loses frames,
		// so re-fetch page 1 in place. The heartbeat keeps the socket alive
		// through idle periods; this path only runs on a genuine drop.
		const offReconnect = onWebSocketReconnect(() => {
			void resync();
		});
		return () => {
			if (wsTimer != null) clearTimeout(wsTimer);
			wsTimer = null;
			wsRefreshIds.clear();
			offEvents();
			offReconnect();
		};
	});

	function handleRowEvent(event: WsDocumentEvent): void {
		const id = String(event.payload?.id ?? '');
		if (!id) return;
		if (event.event === 'created') {
			// A foreign create never inserts (R2) — the chip offers the refresh.
			// This session's own create lands through the create path; its WS
			// frame usually arrives before the POST response and is dropped
			// once the row exists.
			if (rowIndex.has(id)) return;
			staleCount += 1;
			return;
		}
		if (event.event === 'deleted') {
			if (!rowIndex.has(id)) return;
			rows = rows.filter((row) => rowKey(row) !== id);
			return;
		}
		// `updated` and every named action event: a content change on a
		// loaded row — patch it in place, debounced per burst.
		if (!rowIndex.has(id)) return;
		wsRefreshIds.add(id);
		if (wsTimer != null) return;
		wsTimer = setTimeout(() => {
			wsTimer = null;
			const ids = [...wsRefreshIds];
			wsRefreshIds.clear();
			for (const rowId of ids) void refreshRow(rowId);
		}, 200);
	}

	async function refreshRow(id: string): Promise<void> {
		try {
			const saved = await datasource.doc(id).show();
			patchRow(id, flattenDocument(saved));
		} catch {
			// A failed refresh keeps the row as it is — the next event retries.
		}
	}

	/** Update one row's values in place — the row keeps its position (R2). */
	function patchRow(id: string, fresh: T): void {
		rows = rows.map((row) => (rowKey(row) === id ? fresh : row));
	}

	// ── Cell selection & keyboard ────────────────────────────────────────

	const selection = createSelection();
	const selRange = $derived.by<CellRange | null>(() => {
		const a = selection.anchor;
		const f = selection.focus;
		if (!a || !f) return null;
		const ar = visualRowOf(a);
		const fr = visualRowOf(f);
		if (ar === -2 || fr === -2) return null;
		return {
			rowStart: Math.min(ar, fr),
			rowEnd: Math.max(ar, fr),
			colStart: Math.min(a.col, f.col),
			colEnd: Math.max(a.col, f.col)
		};
	});
	const selSize = $derived(
		selRange
			? (selRange.rowEnd - selRange.rowStart + 1) * (selRange.colEnd - selRange.colStart + 1)
			: 0
	);

	/** A primary press started on a grid cell or gutter and is still down.
	 *  Only it arms the drag-select (see `cellMouseEnter`). */
	let pressArmed = false;

	const maxRow = $derived(rows.length - 1);
	const maxCol = $derived(columns.length - 1);

	/**
	 * The visual (buffer) index of a selection position — `-1` on the draft
	 * row, `-2` when the id no longer resolves. A `-2` prunes out of the
	 * range (the prune effect clears the selection outright).
	 */
	function visualRowOf(pos: { rowId: string | null } | null | undefined): number {
		if (!pos) return -2;
		if (pos.rowId === null) return draftActive ? -1 : -2;
		return rowIndex.get(pos.rowId) ?? -2;
	}

	/** The id at a visual buffer index — `null` on the draft row (and on an
	 *  index past the data, which the prune effect then reconciles). */
	function idAtVisual(r: number): string | null {
		const row = rows[r];
		return row ? rowKey(row) : null;
	}

	// A selection cannot outlive its rows: an id the buffer no longer holds
	// (a remote delete, a rebuild that dropped it) clears the selection.
	// The write only fires while the condition holds, so it cannot loop.
	$effect(() => {
		void rowIndex;
		void draftActive;
		const gone = (p: { rowId: string | null } | null): boolean =>
			p != null && (p.rowId === null ? !draftActive : !rowIndex.has(p.rowId));
		if (gone(selection.anchor) || gone(selection.focus)) selection.clear();
	});

	/** The row item the focus cell sits on — Enter/Space open its peek.
	 *  `null` on the draft row: a pending new row has nothing to peek. */
	const focusItem = $derived.by<T | null>(() => {
		const focus = selection.focus;
		if (!focus || focus.rowId === null) return null;
		return rows[rowIndex.get(focus.rowId) ?? -1] ?? null;
	});

	function cellMouseDown(rowId: string | null, c: number, e: MouseEvent) {
		// The press keeps its focus inside the grid: the browser default would
		// park it on the pressed inner control (a reference capsule, the
		// boolean toggle), and the next keyboard move would light the
		// user-agent focus ring there while the selection ring sits elsewhere.
		e.preventDefault();
		// A mousedown on another cell commits the open editor first — the
		// spreadsheet norm. An unparseable draft cancels instead.
		if (editing && (editing.rowId !== rowId || editing.c !== c)) {
			editorApi?.commitFromOutside();
		}
		// A press on the dormant ghost row stages the draft — the row itself
		// is the create affordance.
		if (rowId === null && !draftActive) {
			beginNewRow();
			return;
		}
		// This press arms the drag-select — a press inside the open editor
		// never reaches here (the editor's shell stops it).
		pressArmed = true;
		if (e.shiftKey) {
			selection.extendTo(rowId, c, maxCol);
		} else {
			selection.setFocus(rowId, c, maxCol);
		}
		refocusCell(visualRowOf(selection.focus), c);
	}

	/** Drag-select: the primary button is already down, hovering extends.
	 *  Only a press that started on the grid's own cells may drag — the enum
		list closes its editor under the held button, and the cells exposed
		underneath must not sweep-select. */
	function cellMouseEnter(rowId: string | null, c: number, e: MouseEvent) {
		tipHover = { rowId, c };
		if (!pressArmed) return;
		if ((e.buttons & 1) === 0) return;
		if (e.shiftKey) return;
		selection.extendTo(rowId, c, maxCol);
	}

	/** The pointer left the cell — its hover-held failure label drops. */
	function cellMouseLeave(rowId: string | null, c: number): void {
		if (tipHover && tipHover.rowId === rowId && tipHover.c === c) tipHover = null;
	}

	/** The gutter cell the pointer sits on — it swaps the line number for
	 *  the row's open button (the peek drawer affordance). */
	let gutterHover: string | null = $state(null);

	/** Gutter click selects the whole row (all data columns of the row). */
	function gutterMouseDown(rowId: string, e: MouseEvent) {
		if (maxCol < 0) return;
		if (editing) editorApi?.commitFromOutside();
		pressArmed = true;
		if (e.shiftKey && selRange) {
			selection.extendTo(rowId, maxCol, maxCol);
		} else {
			selection.setFocus(rowId, 0, maxCol);
			selection.extendTo(rowId, maxCol, maxCol);
		}
	}

	// ── Cell editing (the editors phase) ─────────────────────────────────

	/** The open editor: its row id (null on the draft row), column, and the
	 *  seed char (type-to-edit). */
	let editing = $state<{ rowId: string | null; c: number; seed: string | null } | null>(null);
	/** The open shell's API — the outside-commit request goes through it. */
	let editorApi: { commitFromOutside(): void } | null = $state(null);
	/** The scrolling frame — cell focus restore looks cells up here. */
	let gridEl: HTMLElement | null = $state(null);

	/** Per-cell write state, keyed rowId → colKey. `saving` dims the cell;
	 *  `error` keeps the typed text under an error frame — Esc reverts. A
	 *  paste mark carries a `mark` token and fades out on a timer; a write
	 *  error (422) carries none and stays until Esc or a newer write. */
	interface CellPending {
		status: 'saving' | 'error';
		value: unknown;
		/** The pre-write value — the Esc revert of a failed cell. */
		before?: unknown;
		/** The failure message (the 422's text) — the cell's tooltip. */
		message?: string;
		/** The paste-mark token the fade schedule keys off. */
		mark?: number;
		/** The mark's fade phase — the CSS eases the frame out. */
		fading?: boolean;
	}
	let pending = $state<Map<string, Map<string, CellPending>>>(new Map());
	/** Rows the session locks read-only after a 403 — the backend denied the
	 *  write; the UI stops offering it. */
	let lockedRows = $state<Set<string>>(new Set());

	/** One PATCH per row, at most 4 rows in flight, undo entries recorded
	 *  from the `before` diffs the callers pass. Integer-family values the
	 *  lossless parse holds as exact strings (an int64 past 2^53) ride the
	 *  PATCH as raw JSON numbers — the backend refuses them quoted. */
	const writeQueue = createWriteQueue((rowId, diff) =>
		datasource.doc(rowId).update(encodeLosslessIntFields(diff, exactIntKeys()))
	);

	/** The user-gesture counter — one gesture (a cell commit, a flip, a
	 *  whole pasted block) shares one action id, the undo unit's identity. */
	let actionSeq = 0;

	/** The field keys whose stored value is an exact integer count — an
	 *  `integer` field, or `duration`'s seconds. Their model form for a
	 *  big value is the lossless parse's decimal string, and only the wire
	 *  form must go back to a number. */
	function exactIntKeys(): Set<string> {
		const keys = new Set<string>();
		for (const field of doctype?.fields ?? []) {
			if (field.type === 'integer' || field.type === 'duration') keys.add(field.key);
		}
		return keys;
	}

	// ── The create affordance (`allow_create`) ──────────────────────

	/** The ghost row's visual index — one above the first buffer row; `-2`
	 *  when create is off (never matches a rendered row). */
	const newRowVisual = $derived(canCreateRow ? -1 : -2);

	/** The new-row draft — only committed user values. Declared defaults
	 *  never enter it: they preview from the schema and the server fills
	 *  them at create time. */
	let newDraft = $state<Record<string, unknown>>({});

	/** The rejected create's per-cell messages, keyed by column key — the
	 *  invalid state that holds until the value is fixed or Esc clears the
	 *  draft. */
	let newErrors = $state<Map<string, string>>(new Map());

	/** A create is in flight — the row dims; commits stage into the draft. */
	let creating = $state(false);

	/** The writable columns' declared defaults — the draft row's preview. */
	const newDefaults = $derived(
		canCreateRow && doctype ? newRowDefaults(columns, newRowFields(doctype)) : {}
	);

	/** The required-no-default fields the draft still misses (column-backed
	 *  ones — the client gate's only honest scope). The schema adds the
	 *  composition parent as required for an owned-child doctype. */
	const newMissingKeys = $derived.by<Set<string>>(() => {
		if (!canCreateRow || !doctype) return new Set();
		return new Set(missingRequired(newDraft, columns, newRowFields(doctype)).map((f) => f.key));
	});

	const newDirty = $derived(canCreateRow && draftActive && draftDirty(newDraft));

	/** The first writable column — the clean row's prompt sits there. */
	const newPromptCol = $derived.by<number>(() => {
		for (let c = 0; c < columns.length; c++) {
			if (newCellWritable(columns[c])) return c;
		}
		return -1;
	});

	/** Rows created here that the active filter excludes — dimmed with the
	 *  "hidden by filter" marker until the next rebuild re-asks the server. */
	let filteredIds = $state<Set<string>>(new Set());

	/** The most recent created row — the brief highlight window (R3). */
	let justCreatedId = $state<string | null>(null);

	/** The draft row's per-column writability — the column flag plus the
	 *  field gates. The row's grant is the viewer's `create`, not `update`
	 *  (a create-only role still types the draft row). The parent column
	 *  resolves writable through {@link newFieldFor} — the ghost row names
	 *  the composition parent; existing rows never do. */
	function newCellWritable(col: GridColumn): boolean {
		if (!doctype || col.editable === false) return false;
		if (SYSTEM_TS_KEYS.has(col.key)) return false;
		const field = newFieldFor(col);
		if (!field || field.read_only || field.write_only) return false;
		return WRITABLE_FIELD_TYPES.has(field.type);
	}

	/** The value a draft cell previews — the committed draft value, else
	 *  the declared default. An explicitly cleared cell shows empty: the
	 *  body omits the key, so the server refills the default on create. */
	function newCellValue(key: string): unknown {
		if (key in newDraft) return newDraft[key];
		return newDefaults[key];
	}

	/** The created row's first writable column — the R3 focus target. */
	function firstWritableColumn(row: T): number {
		for (let c = 0; c < columns.length; c++) {
			if (cellWritable(row, columns[c])) return c;
		}
		return -1;
	}

	/** Stage the draft row — activate the ghost create row and put the
	 *  selection on its first writable cell. */
	function beginNewRow(): void {
		if (!canCreateRow || draftActive) return;
		draftActive = true;
		void tick().then(() => {
			const c = Math.max(0, newPromptCol);
			selection.setFocus(null, c, maxCol);
			refocusCell(-1, c);
		});
	}

	/** Where a draft commit sends the selection: Tab walks right, Enter
	 *  stays (the draft row holds the focus — Excel's wrap needs a row
	 *  below that does not exist yet). */
	function moveAfterNewRowCommit(c: number, move: CommitMove, targetRowId: string | null): void {
		const nextCol = move === 'right' ? Math.min(maxCol, c + 1) : c;
		selection.setFocus(targetRowId, nextCol, maxCol);
		const f = selection.focus;
		if (f) refocusCell(visualRowOf(f), f.col);
	}

	/**
	 * The ghost row's create call. An owned-child doctype routes through the
	 * parent's nested route (`doc(parent).children(rel)`) — the flat create
	 * answers 422 by design, the nested one stamps `meta.parent_id` from the
	 * URL. The draft's `parent_id` names the parent row; the parent
	 * definition's `children` map supplies the relation key, resolved through
	 * the same helpers the create form uses. A composition link the parent
	 * definition does not declare (the `Doctype::Check` `:composition`
	 * break) refuses with the form's broken-link message instead of a doomed
	 * server round-trip.
	 */
	async function createGhostRow(body: Record<string, unknown>): Promise<DocumentResponse<T>> {
		const parentId = body['parent_id'];
		const memberOf = doctype?.member_of;
		if (!doctype || !driver || !memberOf || typeof parentId !== 'string' || parentId === '') {
			return datasource.create(body as T);
		}
		const parentQualified = `${doctype.domain}.${memberOf}`;
		const raw =
			driver.getDoctypeDefinition(parentQualified) ??
			(await DoctypeRegistry.cached(driver)).doctypeDefinitions.get(parentQualified);
		const rel = raw ? resolveParentRel(raw, doctype.doctype) : null;
		if (!rel) {
			throw new DataSourceError(422, m.doc_form_parent_broken({ doctype: memberOf }));
		}
		const content = { ...body };
		delete content['parent_id'];
		return driver
			.domain(doctype.domain)
			.doctype(memberOf)
			.doc(parentId)
			.children(rel)
			.create(content) as Promise<DocumentResponse<T>>;
	}

	/**
	 * One draft cell's commit — stage into the draft, then create as soon
	 * as the client gate passes. A blocked create (required fields still
	 * missing) stays silent after the first heads-up: the missing cells
	 * carry the inline hint. A refused create (422) keeps the draft under
	 * error frames — the invalid state holds until the value is fixed (the
	 * next commit retries) or Esc clears the draft. A 403 reverts the draft
	 * and locks the ghost row off for the session.
	 *
	 * The created row lands at the top of the buffer, under the ghost
	 * row (R3): no refetch, so the server's sort cannot move it away. It
	 * is selected by id, highlighted, and its first editable cell takes
	 * the focus.
	 */
	async function commitNewRowCell(c: number, value: unknown, move: CommitMove): Promise<void> {
		const col = columns[c];
		if (!col || !doctype) return;
		const wasDirty = newDirty;
		const next = { ...newDraft };
		if (value === null || value === '') delete next[col.key];
		else next[col.key] = value;
		newDraft = next;
		// A fresh value replaces a failed one — the paste's stale-frame rule.
		if (newErrors.has(col.key)) {
			const cleared = new Map(newErrors);
			cleared.delete(col.key);
			newErrors = cleared;
		}

		const missing = missingRequired(newDraft, columns, newRowFields(doctype));
		if (missing.length > 0) {
			// One heads-up when the row first blocks; the inline hints on the
			// missing cells carry the rest (a toast per commit is noise).
			if (!wasDirty) {
				toast({ message: m.grid_new_row_fill({ field: missing[0].title ?? missing[0].key }) });
			}
			moveAfterNewRowCommit(c, move, null);
			return;
		}

		const body = newRowBody(newDraft);
		if (Object.keys(body).length === 0) {
			moveAfterNewRowCommit(c, move, null);
			return;
		}
		// One create at a time: a commit that lands while one flies only
		// stages — on success the delta PATCH carries it onto the created
		// row; on failure the draft keeps it for the next attempt.
		if (creating) {
			moveAfterNewRowCommit(c, move, null);
			return;
		}

		creating = true;
		const action = ++actionSeq;
		try {
			const saved = await createGhostRow(body);
			// Flatten the created projection onto the row shape, the same
			// fold the loader applies to list items.
			const createdRow = flattenDocument(saved);
			const createdId = String(saved.meta.id);
			// The values typed while the create flew stage onto the created
			// row through the normal write path (undo-able, one gesture).
			const delta: Record<string, unknown> = {};
			for (const [key, staged] of Object.entries(newDraft)) {
				if (!valueEquals(body[key], staged)) delta[key] = staged;
			}
			creating = false;
			newDraft = {};
			newErrors = new Map();
			// Merge by id (R2): the row's own WS frame can land before the
			// POST response; one copy survives either way. A fresh insert
			// takes the top of the buffer — the ghost row's position (R3) —
			// and answers one count the chip may have already booked.
			const known = rows.some((row) => rowKey(row) === createdId);
			if (!known) {
				rows = [createdRow, ...rows];
				if (!totalCapped && totalRows != null) totalRows += 1;
				if (staleCount > 0) staleCount -= 1;
			}
			// A created row the active filter excludes stays visible (a
			// create never hides a row) but dimmed until the next rebuild.
			if (!rowMatchesFilters(createdRow as Record<string, unknown>, buildFilters())) {
				const dimmed = new Set(filteredIds);
				dimmed.add(createdId);
				filteredIds = dimmed;
			}
			draftActive = false;
			justCreatedId = createdId;
			setTimeout(() => {
				if (justCreatedId === createdId) justCreatedId = null;
			}, CREATED_FLASH_MS);
			void tick().then(() => {
				const first = firstWritableColumn(createdRow);
				const baseCol = first >= 0 ? first : Math.min(c, maxCol);
				const nextCol = move === 'right' ? Math.min(maxCol, baseCol + 1) : baseCol;
				selection.setFocus(createdId, nextCol, maxCol);
				refocusCell(visualRowOf(selection.focus), nextCol);
				if (Object.keys(delta).length > 0) void commitDiff(createdId, delta, action);
			});
		} catch (err) {
			creating = false;
			if (err instanceof DataSourceError && err.status === 403) {
				newDraft = {};
				newErrors = new Map();
				draftActive = false;
				createLocked = true;
				toast({ message: errorMessage(err, m.common_save_failed()), variant: 'error' });
				return;
			}
			// The refused create keeps the draft on the row: the cells the 422
			// details name take the error frame; the committed cell falls back
			// when the failure has no usable field list (the invalid state).
			const marks = new Map<string, string>();
			const details = err instanceof DataSourceError ? err.details : undefined;
			if (details) {
				for (const detail of details) {
					if (!detail.field) continue;
					const key = detail.field.split('.')[0];
					if (columns.some((column) => column.key === key)) {
						marks.set(key, renderValidationError(detail));
					}
				}
			}
			if (marks.size === 0) marks.set(col.key, errorMessage(err, m.common_save_failed()));
			newErrors = marks;
			toast({ message: errorMessage(err, m.common_save_failed()), variant: 'error' });
			moveAfterNewRowCommit(c, move, null);
		}
	}

	function pendingFor(rowId: string, key: string): CellPending | undefined {
		return pending.get(rowId)?.get(key);
	}

	function setPending(rowId: string, key: string, entry: CellPending | null): void {
		const outer = new Map(pending);
		if (entry == null) {
			const inner = outer.get(rowId);
			if (!inner) return;
			const next = new Map(inner);
			next.delete(key);
			if (next.size === 0) outer.delete(rowId);
			else outer.set(rowId, next);
		} else {
			const next = new Map(outer.get(rowId) ?? new Map<string, CellPending>());
			next.set(key, entry);
			outer.set(rowId, next);
		}
		pending = outer;
	}

	/** A rebuild never clobbers a cell in flight or under a local error —
	 *  the pending values re-apply on top of the refreshed rows by id. */
	function reapplyPending(): void {
		if (pending.size === 0) return;
		const reapply = new Map<string, Map<string, CellPending>>();
		for (const [rowId, inner] of pending) reapply.set(rowId, new Map(inner));
		rows = rows.map((row) => {
			const id = rowKey(row);
			const inner = reapply.get(id);
			if (!inner) return row;
			const next = { ...(row as Record<string, unknown>) };
			for (const [key, entry] of inner) next[key] = entry.value;
			return next as T;
		});
	}

	/** Rows with a write in flight — their computed (`data`) cells dim. */
	const savingRows = $derived.by(() => {
		const set = new Set<string>();
		for (const [rowId, inner] of pending) {
			for (const entry of inner.values()) {
				if (entry.status === 'saving') {
					set.add(rowId);
					break;
				}
			}
		}
		return set;
	});

	/** Rows with a failed write — their gutter reads danger while the
	 *  failing cells carry the frames. */
	const errorRows = $derived.by(() => {
		const set = new Set<string>();
		for (const [rowId, inner] of pending) {
			for (const entry of inner.values()) {
				if (entry.status === 'error') {
					set.add(rowId);
					break;
				}
			}
		}
		return set;
	});

	/** The first failed cell's message — the gutter tooltip's text. */
	function rowErrorTitle(rowId: string): string | undefined {
		const inner = pending.get(rowId);
		if (!inner) return undefined;
		for (const entry of inner.values()) {
			if (entry.status === 'error') return entry.message;
		}
		return undefined;
	}

	/** The failure label's pointer position — the hovered cell. The label
	 *  shows only under the pointer: it appears when the pointer enters the
	 *  failing cell and drops the moment it leaves (the frame stays). */
	let tipHover = $state<{ rowId: string | null; c: number } | null>(null);

	/** Whether the column's field is writable at all — the column flag
	 *  (`editable: false`) and the system timestamp columns also gate. */
	function colEditable(col: GridColumn): boolean {
		if (col.editable === false) return false;
		if (!doctype || SYSTEM_TS_KEYS.has(col.key)) return false;
		const field = fieldFor(col);
		if (!field) return false;
		if (field.read_only || field.write_only) return false;
		if (!WRITABLE_FIELD_TYPES.has(field.type)) return false;
		return can(`${doctype!.domain}.${doctype!.doctype}`, 'update');
	}

	/** Per-cell editability — the column gate plus the row's 403 lock. */
	function cellWritable(item: T, col: GridColumn): boolean {
		if (!colEditable(col)) return false;
		return !lockedRows.has(rowKey(item));
	}

	function openEditor(seed: string | null): void {
		const focus = selection.focus;
		if (!focus || editing) return;
		const col = columns[focus.col];
		if (!col) return;
		if (focus.rowId === null) {
			// The draft row: writable non-boolean columns take the editor —
			// the row's grant is `create`, not `update`.
			if (fieldFor(col)?.type === 'boolean') return;
			if (!newCellWritable(col)) return;
			editing = { rowId: null, c: focus.col, seed };
			return;
		}
		const item = rows[rowIndex.get(focus.rowId) ?? -1];
		if (!item) return;
		if (fieldFor(col)?.type === 'boolean') return; // booleans have no edit mode
		if (!cellWritable(item, col)) return;
		editing = { rowId: focus.rowId, c: focus.col, seed };
	}

	function closeEditor(): void {
		editing = null;
	}

	/** Set one cell in the row store — the optimistic apply and the revert. */
	function applyCell(rowId: string, key: string, value: unknown, updatedAt?: string): void {
		rows = rows.map((row) => {
			if (rowKey(row) !== rowId) return row;
			const next = { ...(row as Record<string, unknown>), [key]: value };
			if (updatedAt != null) next.updated_at = updatedAt;
			return next as T;
		});
	}

	/**
	 * Write one row's cells: optimistic apply, one queued PATCH carrying the
	 * whole diff, then the response settles it. A 403 reverts the row, toasts,
	 * and locks it for the session; any other failure (422, network) keeps the
	 * written values on the cells under the error state — Esc reverts. Keys
	 * whose value already matches the row drop — a no-op never PATCHes.
	 * `action` marks a user gesture: the resolved write records an undo
	 * entry under it. Undo and redo writes omit it — they never record.
	 * An edit never reorders: the buffer merges the result by id (R4).
	 * Resolves `true` when the write landed or was a no-op, `false` when
	 * the PATCH failed — the undo and redo presses count the failures.
	 */
	async function commitDiff(
		rowId: string,
		changes: Record<string, unknown>,
		action?: number
	): Promise<boolean> {
		const item = rows[rowIndex.get(rowId) ?? -1] as Record<string, unknown> | undefined;
		if (!item) return false;
		const effective: Record<string, unknown> = {};
		const before: Record<string, unknown> = {};
		for (const [key, value] of Object.entries(changes)) {
			const current = item[key];
			if (valueEquals(current, value)) continue;
			effective[key] = value;
			before[key] = current;
		}
		if (Object.keys(effective).length === 0) return true;
		for (const key of Object.keys(effective)) {
			applyCell(rowId, key, effective[key]);
			setPending(rowId, key, { status: 'saving', value: effective[key] });
		}
		try {
			const saved = (await writeQueue.push(rowId, effective, { before, action })) as
				| DocumentResponse<T>
				| undefined;
			for (const key of Object.keys(effective)) setPending(rowId, key, null);
			if (saved?.meta) {
				for (const key of Object.keys(effective)) {
					applyCell(rowId, key, effective[key], saved.meta.updated_at);
				}
				// Computed columns refresh from the PATCH response — the
				// backend recomputed them server-side on this write.
				const content = saved.data as Record<string, unknown> | undefined;
				if (doctype && content) {
					for (const field of doctype.fields) {
						if (field.type === 'data' && field.key in content) {
							applyCell(rowId, field.key, content[field.key]);
						}
					}
				}
			}
			return true;
		} catch (err) {
			if (err instanceof DataSourceError && err.status === 403) {
				for (const key of Object.keys(effective)) {
					setPending(rowId, key, null);
					applyCell(rowId, key, before[key]);
				}
				const next = new Set(lockedRows);
				next.add(rowId);
				lockedRows = next;
				toast({ message: errorMessage(err, m.common_save_failed()), variant: 'error' });
			} else {
				// The cells the 422 details name speak through the validation
				// catalogue (the create path's rule); the other written cells
				// keep the generic failure text — nothing on the PATCH landed.
				const details = err instanceof DataSourceError ? err.details : undefined;
				const marks = new Map<string, string>();
				if (details) {
					for (const detail of details) {
						if (!detail.field) continue;
						const key = detail.field.split('.')[0];
						if (key in effective && columns.some((column) => column.key === key)) {
							marks.set(key, renderValidationError(detail));
						}
					}
				}
				const fallback = errorMessage(err, m.common_save_failed());
				for (const key of Object.keys(effective)) {
					setPending(rowId, key, {
						status: 'error',
						value: effective[key],
						before: before[key],
						message: marks.get(key) ?? fallback
					});
				}
			}
			return false;
		}
	}

	/** One cell of a row — the editors' path onto the shared diff write. */
	async function commitCell(
		rowId: string,
		c: number,
		value: unknown,
		action?: number
	): Promise<void> {
		const col = columns[c];
		if (!col) return;
		await commitDiff(rowId, { [col.key]: value }, action);
	}

	/** Booleans have no edit mode — the flip IS the write (the Table's
	 *  inline toggle, generalized through the queue). */
	function flipBoolean(rowId: string, c: number): void {
		const col = columns[c];
		const item = rows[rowIndex.get(rowId) ?? -1];
		if (!col || !item || !cellWritable(item, col)) return;
		if (fieldFor(col)?.type !== 'boolean') return;
		const current = (item as Record<string, unknown>)[col.key];
		void commitCell(rowId, c, current !== true, ++actionSeq);
	}

	/** ⌘Z — invert the newest action, one gesture per press: a cell commit,
	 *  a flip, or a whole pasted block. The press first waits for the writes
	 *  already queued, so a paste whose rows are still in flight pops as one
	 *  unit. Cells the row no longer carries (changed since) skip; the rest
	 *  reverts through the queue, unrecorded. The popped group moves to the
	 *  redo stack — ⌘⇧Z re-applies it. A revert the backend refuses is loud:
	 *  one toast counts the failed rows; the cells keep their error frames. */
	async function undo(): Promise<void> {
		await writeQueue.settle();
		const group = writeQueue.popUndoAction();
		if (!group) return;
		writeQueue.pushRedo(group);
		let skipped = false;
		const reverts: Promise<boolean>[] = [];
		for (const entry of group) {
			const row = rows[rowIndex.get(entry.rowId) ?? -1] as Record<string, unknown> | undefined;
			if (!row) {
				skipped = true;
				continue;
			}
			const revert: Record<string, unknown> = {};
			for (const [key, after] of Object.entries(entry.after)) {
				if (!valueEquals(row[key], after)) skipped = true;
				else revert[key] = entry.before[key];
			}
			if (Object.keys(revert).length > 0) reverts.push(commitDiff(entry.rowId, revert));
		}
		const failed = (await Promise.all(reverts)).filter((ok) => !ok).length;
		if (failed > 0) {
			toast({
				message:
					failed === 1
						? m.grid_undo_failed({ count: failed })
						: m.grid_undo_failed_plural({ count: failed }),
				variant: 'error'
			});
		}
		if (skipped) {
			toast({ message: m.grid_undo_skipped(), variant: 'error' });
		}
	}

	/** ⌘⇧Z — re-apply the newest undone action. The press waits for the
	 *  writes already queued, so a redo never races the undo it inverts.
	 *  Cells the row no longer carries (changed since the undo) skip. The
	 *  group returns to the undo stack, so ⌘Z inverts it again. A failed
	 *  re-apply is loud, the undo press's contract. */
	async function redo(): Promise<void> {
		await writeQueue.settle();
		const group = writeQueue.popRedo();
		if (!group) return;
		writeQueue.restoreUndo(group);
		let skipped = false;
		const applies: Promise<boolean>[] = [];
		for (const entry of group) {
			const row = rows[rowIndex.get(entry.rowId) ?? -1] as Record<string, unknown> | undefined;
			if (!row) {
				skipped = true;
				continue;
			}
			const apply: Record<string, unknown> = {};
			for (const [key, before] of Object.entries(entry.before)) {
				if (!valueEquals(row[key], before)) skipped = true;
				else apply[key] = entry.after[key];
			}
			if (Object.keys(apply).length > 0) applies.push(commitDiff(entry.rowId, apply));
		}
		const failed = (await Promise.all(applies)).filter((ok) => !ok).length;
		if (failed > 0) {
			toast({
				message:
					failed === 1
						? m.grid_redo_failed({ count: failed })
						: m.grid_redo_failed_plural({ count: failed }),
				variant: 'error'
			});
		}
		if (skipped) {
			toast({ message: m.grid_redo_skipped(), variant: 'error' });
		}
	}

	/**
	 * Move the selection one step from the focus cell — the keyboard's row
	 * arithmetic. The store holds ids; the order lives here. The first move
	 * on an empty selection lands where the table's row navigation lands:
	 * ↓/→ on the first row, ↑/← on the last.
	 */
	function navMove(dr: number, dc: number, extend: boolean): void {
		const maxC = columns.length - 1;
		if (maxC < 0) return;
		const minRow = draftActive ? -1 : 0;
		const maxR = rows.length - 1;
		if (maxR < minRow) return;
		const focus = selection.focus;
		const focusVisual = visualRowOf(focus);
		if (!focus || focusVisual < -1) {
			const r = dr < 0 ? maxR : minRow;
			selection.setFocus(idAtVisual(r), 0, maxC);
		} else {
			const r = focusVisual + dr;
			// Up from the first row enters the ghost create row — a move (not
			// an extend) stages the draft and takes the focus.
			if (r < 0 && !draftActive && !extend) {
				beginNewRow();
				return;
			}
			const rc = Math.min(maxR, Math.max(minRow, r));
			const c = Math.min(maxC, Math.max(0, focus.col + dc));
			const rowId = rc < 0 ? null : idAtVisual(rc);
			if (extend) selection.extendTo(rowId, c, maxC);
			else selection.setFocus(rowId, c, maxC);
		}
		focusAfterMove();
	}

	function navHome(): void {
		const maxC = columns.length - 1;
		if (maxC < 0) return;
		// The grid's top-left cell is the ghost create row when it renders.
		if (canCreateRow && !draftActive) {
			beginNewRow();
			return;
		}
		selection.setFocus(draftActive ? null : idAtVisual(0), 0, maxC);
		focusAfterMove();
	}

	function navEnd(): void {
		const maxC = columns.length - 1;
		if (maxC < 0 || rows.length === 0) return;
		selection.setFocus(idAtVisual(rows.length - 1), 0, maxC);
		focusAfterMove();
	}

	/** The editor's commit — close, write, then move as the key asked. A
	 *  keyboard commit refocuses a cell: the unmounting input drops focus
	 *  to the body, and the next chord (⌘Z, Esc) must still reach the grid. */
	function handleEditorCommit(value: unknown, move: CommitMove): void {
		const current = editing;
		closeEditor();
		if (!current) return;
		if (current.rowId === null) {
			// The draft row's commit stages into the draft and drives the
			// create attempt — it owns the selection move.
			void commitNewRowCell(current.c, value, move);
			return;
		}
		void commitCell(current.rowId, current.c, value, ++actionSeq);
		if (move === 'down') navMove(1, 0, false);
		else if (move === 'right') navMove(0, 1, false);
		else if (!refocusCell(visualRowOf(current), current.c)) gridEl?.focus();
	}

	function handleEditorCancel(): void {
		const current = editing;
		closeEditor();
		if (current && !refocusCell(visualRowOf(current), current.c)) gridEl?.focus();
	}

	/** Put the DOM focus back on a cell — the keyboard lives there. False
	 *  when the cell is not rendered (virtualized out, or the row is gone). */
	function refocusCell(r: number, c: number): boolean {
		if (r < 0 && r !== -1) return false;
		const el = gridEl?.querySelector<HTMLElement>(`[data-row="${r}"][data-col="${c}"]`);
		if (!el) return false;
		el.focus();
		return true;
	}

	/** Keep the focused cell clear of the frozen stack. The sticky columns
	 *  overlay whatever scrolls under them, and a cell that stays inside the
	 *  scroll box's rectangle never triggers the browser's own focus scroll —
	 *  the reported trap: moving back to the first column after the frozen
	 *  ones left it hidden behind them for good. Scrolls the box so the cell
	 *  sits just right of the frozen boundary, or inside its right edge. */
	function ensureCellVisible(r: number, c: number): void {
		const el = scrollEl;
		if (!el) return;
		const cell = el.querySelector<HTMLElement>(`[data-row="${r}"][data-col="${c}"]`);
		if (!cell) return;
		const cr = cell.getBoundingClientRect();
		const sr = el.getBoundingClientRect();
		// The frozen stack's right edge — any row carries it at the same
		// viewport offset (the header included).
		const frozenLast = el.querySelector<HTMLElement>('.g-cell.frozen-last');
		const boundary = frozenLast ? frozenLast.getBoundingClientRect().right : sr.left;
		let next = el.scrollLeft;
		if (cr.right > sr.right) next += cr.right - sr.right;
		else if (cr.left < boundary) next -= boundary - cr.left;
		if (next !== el.scrollLeft) el.scrollLeft = next;
	}

	/** A keyboard move carries the DOM focus to the new focus cell — the
	 *  selection ring and the focused element never disagree, and the view
	 *  follows the move. A virtualized row scrolls into view first; a gone
	 *  cell falls back to the container so the next keypress still reaches
	 *  the grid. */
	function focusAfterMove(): void {
		const f = selection.focus;
		if (!f) return;
		const r = visualRowOf(f);
		if (r === -2) {
			gridEl?.focus();
			return;
		}
		ensureRowVisible(r);
		ensureCellVisible(r, f.col);
		if (!refocusCell(r, f.col)) {
			void tick().then(() => {
				if (!refocusCell(r, f.col)) gridEl?.focus();
			});
		}
	}

	/** A failed cell's Esc — drop the typed value, restore the pre-write
	 *  one. Every error cell reverts: the commit moved the selection, so
	 *  the failed cell is usually not the focused one. */
	function revertErrorCells(): void {
		if (pending.size === 0) return;
		const reverts: { rowId: string; key: string; before: unknown }[] = [];
		for (const [rowId, inner] of pending) {
			for (const [key, entry] of inner) {
				if (entry.status === 'error') {
					reverts.push({ rowId, key, before: entry.before });
				}
			}
		}
		for (const rev of reverts) {
			applyCell(rev.rowId, rev.key, rev.before);
			setPending(rev.rowId, rev.key, null);
		}
	}

	/** The TSV block for the current selection (or the focused cell). */
	function selectionTSV(): string | null {
		if (!selRange || rows.length === 0) return null;
		const rowsOut: string[][] = [];
		for (let r = selRange.rowStart; r <= selRange.rowEnd; r++) {
			const item = rows[r] as Record<string, unknown> | undefined;
			if (!item) continue;
			const row = columns
				.slice(selRange.colStart, selRange.colEnd + 1)
				.map((col) => cellCopyText(fieldFor(col), item[col.key]));
			rowsOut.push(row);
		}
		return serializeTSV(rowsOut);
	}

	async function copySelection(): Promise<boolean> {
		const tsv = selectionTSV();
		if (tsv == null) return false;
		return copyText(tsv);
	}

	// ── Paste (Excel → grid) ──────────────────────────────────────────

	/** The native paste on the focused cell — the container hears it bubble.
	 *  An open editor's input keeps its own paste untouched. */
	function handlePaste(e: ClipboardEvent): void {
		if (editing || isTypingTarget(e.target)) return;
		if (!selRange) return;
		const text = e.clipboardData?.getData('text/plain');
		if (!text) return;
		e.preventDefault();
		pasteBlock(text);
	}

	/** The cells the previous paste marked with a parse error. The next
	 *  paste clears them first, so the frames always reflect the latest
	 *  attempt instead of accumulating across retries. */
	let pasteMarked: { rowId: string; key: string }[] = [];

	/** The paste-mark fade timeline — a full-price hold, then a slow ease
	 *  out. Long enough to read, gone without user action. */
	const MARK_HOLD_MS = 5000;
	const MARK_FADE_MS = 3000;
	let markSeq = 0;

	/** The fade schedule for one paste mark: after the hold, flip the
	 *  `fading` phase (the CSS eases the frame out); after the fade, drop
	 *  the entry. Both steps re-check the token — a re-marked cell or a
	 *  real write on it owns the schedule from then on. */
	function scheduleMarkFade(rowId: string, key: string, mark: number): void {
		setTimeout(() => {
			const entry = pendingFor(rowId, key);
			if (entry?.status !== 'error' || entry.mark !== mark || entry.fading) return;
			setPending(rowId, key, { ...entry, fading: true });
			setTimeout(() => {
				const final = pendingFor(rowId, key);
				if (final?.status !== 'error' || final.mark !== mark) return;
				setPending(rowId, key, null);
			}, MARK_FADE_MS);
		}, MARK_HOLD_MS);
	}

	/**
	 * Land a pasted TSV block with its top-left at the selection's top-left.
	 * The block never leaves the loaded rows: rows and columns past it are
	 * skipped, as are read-only cells (counted, one toast). A cell whose text
	 * does not coerce keeps its value and takes the error frame (counted).
	 * Each touched row sends one PATCH; the block is one undo unit — ⌘Z
	 * reverts it in one press.
	 */
	function pasteBlock(text: string): void {
		const block = parseTSV(text);
		const range = selRange;
		if (block.length === 0 || !range || rows.length === 0) return;
		// The previous attempt's frames drop here — a repeated Ctrl+V re-marks
		// only what the new block still fails.
		for (const { rowId, key } of pasteMarked) {
			if (pendingFor(rowId, key)?.status === 'error') setPending(rowId, key, null);
		}
		pasteMarked = [];
		const tz = displayTimezone();
		let skipped = 0;
		let failed = 0;
		let landed = 0;
		const action = ++actionSeq;
		const rowWrites: { rowId: string; changes: Record<string, unknown> }[] = [];
		for (let i = 0; i < block.length; i++) {
			const r = range.rowStart + i;
			if (r > maxRow) {
				skipped += block.slice(i).reduce((n, row) => n + row.length, 0);
				break;
			}
			const item = rows[r] as Record<string, unknown> | undefined;
			if (!item) break;
			const rowId = rowKey(item as T);
			const changes: Record<string, unknown> = {};
			for (let j = 0; j < block[i].length; j++) {
				const c = range.colStart + j;
				if (c > maxCol) {
					skipped += block[i].length - j;
					break;
				}
				const col = columns[c];
				if (!col || !cellWritable(item as T, col)) {
					skipped++;
					continue;
				}
				const field = fieldFor(col);
				if (!field) {
					skipped++;
					continue;
				}
				const result = coercePaste(field, block[i][j], {
					current: item[col.key],
					timezone: tz
				});
				if (!result.ok) {
					failed++;
					pasteMarked.push({ rowId, key: col.key });
					const mark = ++markSeq;
					setPending(rowId, col.key, {
						status: 'error',
						value: item[col.key],
						before: item[col.key],
						message: result.error,
						mark
					});
					scheduleMarkFade(rowId, col.key, mark);
					continue;
				}
				changes[col.key] = result.value;
				// A stale error frame from an earlier failed paste marks text that
				// never landed. This cell now coerces — drop the frame up front:
				// the write may turn out a no-op (the value already matches the
				// row) and never touch the pending state itself.
				if (pendingFor(rowId, col.key)?.status === 'error') {
					setPending(rowId, col.key, null);
				}
			}
			if (Object.keys(changes).length > 0) {
				rowWrites.push({ rowId, changes });
				landed += Object.keys(changes).length;
			}
		}
		for (const { rowId, changes } of rowWrites) void commitDiff(rowId, changes, action);
		if (landed > 0) {
			// The selection covers the pasted block (clamped into the rows).
			selection.setFocus(idAtVisual(range.rowStart), range.colStart, maxCol);
			selection.extendTo(
				idAtVisual(Math.min(range.rowStart + block.length - 1, maxRow)),
				Math.min(range.colStart + block[0].length - 1, maxCol),
				maxCol
			);
			refocusCell(range.rowStart, range.colStart);
		}
		if (skipped > 0) {
			toast({
				message:
					skipped === 1
						? m.grid_paste_readonly({ count: skipped })
						: m.grid_paste_readonly_plural({ count: skipped })
			});
		}
		if (failed > 0) {
			toast({ message: m.grid_paste_unreadable({ count: failed }), variant: 'error' });
		}
	}

	function handleKeydown(e: KeyboardEvent) {
		if (isTypingTarget(e.target)) return;
		const key = e.key;
		// Copy — the one chord the grid owns outside the arrow block.
		if ((e.metaKey || e.ctrlKey) && (key === 'c' || key === 'C')) {
			e.preventDefault();
			void copySelection();
			return;
		}
		// Undo / redo — the session history. ⌘Z walks back one action per
		// press (a multi-row paste reverts in one press); ⌘⇧Z and ⌘Y walk
		// forward.
		if ((e.metaKey || e.ctrlKey) && (key === 'z' || key === 'Z')) {
			e.preventDefault();
			if (e.shiftKey) void redo();
			else void undo();
			return;
		}
		if ((e.metaKey || e.ctrlKey) && (key === 'y' || key === 'Y')) {
			e.preventDefault();
			void redo();
			return;
		}
		// ⌘Home / Ctrl+Home — the top of the buffer (A1).
		if ((e.metaKey || e.ctrlKey) && key === 'Home') {
			e.preventDefault();
			if (scrollEl) scrollEl.scrollTo({ top: 0 });
			// The grid's top-left cell is the ghost create row when it renders.
			if (canCreateRow && !draftActive) {
				beginNewRow();
				return;
			}
			selection.setFocus(draftActive ? null : idAtVisual(0), 0, maxCol);
			focusAfterMove();
			return;
		}
		// ⌘↵ / Ctrl+↵ — open the peek drawer from any cell. Enter alone edits
		// a writable cell (the spreadsheet norm), so the chord is the
		// keyboard's reliable path to the row's document — the same handler
		// the gutter's open button takes.
		if ((e.metaKey || e.ctrlKey) && key === 'Enter') {
			e.preventDefault();
			if (focusItem && onRowClick) onRowClick(focusItem);
			return;
		}
		if (e.metaKey || e.ctrlKey || e.altKey) return;
		const extend = e.shiftKey && key.startsWith('Arrow');
		const focus = selection.focus;
		const focusCol = focus != null ? columns[focus.col] : undefined;
		const focusRowId = focus != null && focus.rowId !== null ? focus.rowId : null;
		const focusRowItem = focusRowId != null ? rows[rowIndex.get(focusRowId) ?? -1] : undefined;
		switch (key) {
			case 'ArrowDown':
				e.preventDefault();
				navMove(1, 0, extend);
				break;
			case 'ArrowUp':
				e.preventDefault();
				navMove(-1, 0, extend);
				break;
			case 'ArrowRight':
				e.preventDefault();
				navMove(0, 1, extend);
				break;
			case 'ArrowLeft':
				e.preventDefault();
				navMove(0, -1, extend);
				break;
			case 'Home':
				e.preventDefault();
				navHome();
				break;
			case 'End':
				e.preventDefault();
				navEnd();
				break;
			case 'Enter':
				// A writable boolean flips in place — Enter and Space both toggle
				// it (booleans have no edit mode). Elsewhere Enter edits a
				// writable cell (the spreadsheet norm), or keeps opening the row
				// like the table's Enter does. The draft row's writable cells
				// take the editor from the create grant.
				if (
					focus &&
					focusRowId !== null &&
					focusCol &&
					focusRowItem &&
					cellWritable(focusRowItem, focusCol) &&
					fieldFor(focusCol)?.type === 'boolean'
				) {
					e.preventDefault();
					flipBoolean(focusRowId, focus.col);
				} else if (
					focus &&
					((focusRowId === null &&
						focusCol &&
						newCellWritable(focusCol) &&
						fieldFor(focusCol)?.type !== 'boolean') ||
						(focusRowItem &&
							focusCol &&
							cellWritable(focusRowItem, focusCol) &&
							fieldFor(focusCol)?.type !== 'boolean'))
				) {
					e.preventDefault();
					openEditor(null);
				} else if (focusItem && onRowClick) {
					e.preventDefault();
					onRowClick(focusItem);
				}
				break;
			case 'F2':
				e.preventDefault();
				openEditor(null);
				break;
			case ' ':
				// Space flips a writable boolean too (Enter and Space both
				// toggle); elsewhere it opens the peek drawer (the object
				// types' only affordance).
				if (
					focus &&
					focusRowId !== null &&
					focusCol &&
					focusRowItem &&
					cellWritable(focusRowItem, focusCol) &&
					fieldFor(focusCol)?.type === 'boolean'
				) {
					e.preventDefault();
					flipBoolean(focusRowId, focus.col);
				} else if (focusItem && onRowClick) {
					e.preventDefault();
					onRowClick(focusItem);
				}
				break;
			case 'Escape':
				// The staged draft values clear first — Esc is the row-level
				// cancel: the draft and its error frames drop, the prompt
				// returns. With a clean draft row, Esc closes it; with no
				// draft, the failed cells revert and the range clears.
				if (newDirty || newErrors.size > 0) {
					newDraft = {};
					newErrors = new Map();
				} else if (draftActive) {
					draftActive = false;
					if (selection.focus?.rowId === null) selection.clear();
				} else {
					revertErrorCells();
					selection.clear();
				}
				break;
			default:
				// A printable char starts the editor with that char — the
				// spreadsheet's type-to-replace. Booleans have no edit mode.
				// The draft row takes the same path from the create grant.
				if (
					key.length === 1 &&
					focus &&
					focusCol &&
					fieldFor(focusCol)?.type !== 'boolean' &&
					(focusRowId === null
						? newCellWritable(focusCol)
						: focusRowItem != null && cellWritable(focusRowItem, focusCol))
				) {
					e.preventDefault();
					openEditor(key);
				}
				break;
		}
	}

	// ── Selection statistics — client-side, over the loaded rows ─────────

	const selStats = $derived.by(() => {
		if (!selRange || selSize < 2) return null;
		let cells = 0;
		let ints = 0;
		let intSum = 0;
		const money = new Map<string, number>();
		for (let r = selRange.rowStart; r <= selRange.rowEnd; r++) {
			const item = rows[r] as Record<string, unknown> | undefined;
			if (!item) continue;
			for (let c = selRange.colStart; c <= selRange.colEnd; c++) {
				const col = columns[c];
				if (!col) continue;
				const value = item[col.key];
				if (value == null) continue;
				cells++;
				const field = fieldFor(col);
				if (field?.type === 'integer' && typeof value === 'number') {
					ints++;
					intSum += value;
				} else if (field?.type === 'money' && typeof value === 'object' && value !== null) {
					const amount = Number((value as Record<string, unknown>).value);
					if (!Number.isFinite(amount)) continue;
					const ticker = String((value as Record<string, unknown>).currency ?? 'USD');
					money.set(ticker, (money.get(ticker) ?? 0) + amount);
				}
			}
		}
		if (cells === 0) return null;
		const moneyText = [...money.entries()]
			.sort(([a], [b]) => a.localeCompare(b))
			.map(([ticker, sum]) => `${ticker} ${fmtNum(sum)}`)
			.join(' · ');
		return {
			cells,
			intSum: ints > 0 ? intSum : null,
			intAvg: ints > 0 ? intSum / ints : null,
			moneyText: moneyText.length > 0 ? moneyText : null
		};
	});

	// ── Schema-aware cell rendering — the Table's renderer, reused ───────

	const SYSTEM_TS_KEYS = new Set(['created_at', 'updated_at']);

	/** System-managed actor columns — a read-only `iam.Account` reference. */
	const SYSTEM_ACTOR_KEYS = new Set(['created_by', 'last_updated_by']);

	/**
	 * Resolve the {@link FieldDef} backing this column. Synthetic timestamp
	 * columns (`created_at` / `updated_at`) are treated as `datetime` even
	 * though they are not part of the doctype's `fields` array — they are
	 * injected by the loader from `meta`. The `parent_id` column of an
	 * owned-child doctype resolves the same way — a read-only reference to
	 * the `member_of` doctype rendered as a clickable capsule.
	 */
	function fieldFor(col: GridColumn): FieldDef | null {
		if (!doctype) return null;
		if (SYSTEM_TS_KEYS.has(col.key)) {
			return { key: col.key, type: 'datetime' };
		}
		if (SYSTEM_ACTOR_KEYS.has(col.key)) {
			const def = SYSTEM_ACTOR_FIELD_DEFS.find((f) => f.key === col.key);
			// Render the account id as a read-only reference so the cell hydrates
			// the `iam.Account` label (the Capsule fallback keeps the raw id).
			return def ? { ...def, type: 'reference', doctype: 'iam.Account' } : null;
		}
		if (col.key === 'parent_id') return parentColumnFieldDef(doctype) ?? null;
		return doctype.fields.find((f) => f.key === col.key) ?? null;
	}

	/** The draft row's field for a column — the display resolution plus one
	 *  override: the parent column resolves WRITABLE here. Existing rows keep
	 *  the read-only capsule (the backend has no move-to-another-parent
	 *  write), but the ghost row must name a parent to create at all — the
	 *  same required parent picker the create form mounts. */
	function newFieldFor(col: GridColumn): FieldDef | null {
		if (doctype && col.key === 'parent_id') {
			const parent = parentFieldDef(doctype);
			if (parent) return parent;
		}
		return fieldFor(col);
	}

	/** `data` (computed) columns show the fx badge — never editable. */
	function isComputed(col: GridColumn): boolean {
		return fieldFor(col)?.type === 'data';
	}

	const colAlign = (col: GridColumn): string => col.align ?? 'left';

	// ── Checkbox selection ───────────────────────────────────────────────

	const checkedSet = $derived(selected ?? new Set<string>());

	const allSelected = $derived(
		selectable && rows.length > 0 && rows.every((d) => checkedSet.has(rowKey(d)))
	);

	const someSelected = $derived(
		selectable && !allSelected && rows.some((d) => checkedSet.has(rowKey(d)))
	);

	const aggLabel = (kind: 'sum' | 'avg'): string =>
		kind === 'sum' ? m.grid_agg_sum() : m.grid_agg_avg();

	const fmtNum = (n: number): string => n.toLocaleString();
</script>

<!-- The press ends wherever the pointer is — the drag disarms globally.
     A window resize commits the open editor (decision 3): the floaters
     placed in viewport coordinates would detach from their anchor. -->
<svelte:window
	onmouseup={() => (pressArmed = false)}
	onresize={() => editing && editorApi?.commitFromOutside()}
/>

<div class="grid-wrap">
	{#if doctype}
		<TableToolbar {doctype} {driver} filters={activeFilters} onFilterChange={handleFilterChange}>
			{#snippet actions()}
				{#if selectable && (selected?.size ?? 0) > 0 && selectedActions}
					{@render selectedActions({ selected: selected ?? new Set<string>(), rows })}
				{:else}
					<!-- The export snippet reads key/label/filter/sort shapes the two
						surface column types share; the grid column type narrows it. -->
					{@render toolbarActions?.({
						columns: columns as unknown as import('$lib/table/types.js').Column<T>[],
						filters: buildFilters() ?? {},
						sort: sort ?? null
					})}
				{/if}
			{/snippet}
		</TableToolbar>
	{/if}
	{#if error}
		<div class="grid-error">{error}</div>
	{/if}

	<!-- Rows created elsewhere — a chip, never an insert (R2). -->
	{#if staleCount > 0}
		<div class="grid-stale" role="status">
			<span class="stale-count">
				{staleCount === 1
					? m.grid_ws_new_rows({ count: staleCount })
					: m.grid_ws_new_rows_plural({ count: staleCount })}
			</span>
			<span class="stale-dot" aria-hidden="true">·</span>
			<button type="button" class="stale-refresh" onclick={() => void rebuild()}>
				{m.grid_ws_refresh()}
			</button>
		</div>
	{/if}

	<div
		class="grid-scroll"
		bind:this={scrollEl}
		bind:clientHeight={viewportH}
		onscroll={handleScroll}
	>
		<div
			class="grid"
			class:col-resizing={resizing !== null}
			style={`--grid-cols: ${gridTemplate}; --row-h: ${ROW_HEIGHT}px; --mark-fade-ms: ${MARK_FADE_MS}ms;`}
			role="grid"
			aria-rowcount={rows.length + (canCreateRow ? 1 : 0)}
			aria-colcount={columns.length + (selectable ? 1 : 0)}
			tabindex="0"
			onkeydown={handleKeydown}
			onpaste={handlePaste}
			bind:this={gridEl}
		>
			<!-- header -->
			<div class="g-row g-head" role="row">
				<div
					class="g-cell gutter head-cell frozen"
					class:frozen-last={lastSticky === 'gutter'}
					style="left: 0"
					aria-hidden="true"
				>
					#
				</div>
				{#if selectable}
					<div
						class="g-cell check head-cell frozen"
						class:frozen-last={lastSticky === 'check'}
						style={`left: ${GUTTER_WIDTH}px`}
						role="columnheader"
						tabindex="-1"
					>
						<Checkbox.Root
							checked={allSelected}
							indeterminate={someSelected}
							onclick={(e) => {
								// Fully controlled: skip bits-ui's internal toggle so the
								// header state follows the `selected` prop, never a stale
								// local flip.
								e.preventDefault();
								onSelectAll?.(rows.map(rowKey));
							}}
							class="cbx"
							aria-label={m.table_select_all_aria()}
						/>
					</div>
				{/if}
				{#each columns as col, i (col.key)}
					{@const sticky = frozenLefts[i]}
					{@const frozenLast =
						sticky != null && i === Math.min(Math.max(0, frozen), columns.length) - 1}
					<div
						class="g-cell head-cell {colAlign(col)}"
						class:frozen={sticky != null}
						class:frozen-last={frozenLast}
						style={sticky != null ? `left: ${sticky}px` : ''}
						role="columnheader"
						tabindex="-1"
						aria-sort={sort?.key === col.key ? (sort.desc ? 'descending' : 'ascending') : undefined}
						aria-colindex={i + 1}
					>
						{#if col.sortable}
							<button type="button" class="head-sort" onclick={() => handleSort(col.key)}>
								<span class="head-label" title={col.label}>{col.label}</span>
								{#if sort?.key === col.key}<span class="sort-arrow" aria-hidden="true"
										>{sort.desc ? '▼' : '▲'}</span
									>{/if}
							</button>
						{:else}
							<span class="head-label" title={col.label}>{col.label}</span>
						{/if}
						{#if isComputed(col)}
							<span class="fx" title={m.grid_fx_read_only()}>fx</span>
						{/if}
						<span
							class="col-resizer"
							class:active={resizing?.key === col.key}
							aria-hidden="true"
							onpointerdown={(e) => startResize(e, col.key, colWidths[i])}
							onpointermove={moveResize}
							onpointerup={endResize}
							onpointercancel={endResize}
						></span>
					</div>
				{/each}
			</div>

			<!-- ghost create row (`allow_create`) — always above the buffer;
			     dormant until a click or a keyboard entry stages the draft.
			     The cells sit inside the row/gridcell pair the ARIA grid
			     structure requires. -->
			{#if canCreateRow}
				{@const newRowLabel = doctype?.label ?? doctype?.doctype ?? ''}
				<div
					class="g-row g-new"
					class:g-new-dormant={!draftActive}
					class:g-new-creating={creating}
					class:g-new-pending={newDirty || newErrors.size > 0}
					role="row"
					aria-rowindex={rows.length + 1}
				>
					<div
						class="g-cell gutter new-gutter frozen"
						class:frozen-last={lastSticky === 'gutter'}
						class:gutter-error={newErrors.size > 0}
						style="left: 0"
						aria-hidden="true"
						title={newErrors.values().next().value}
						onmousedown={(e) => {
							if (!draftActive) {
								e.preventDefault();
								beginNewRow();
							}
						}}
					>
						{#if creating}
							<span class="gutter-spin"></span>
						{:else}
							+
						{/if}
					</div>
					{#if selectable}
						<div
							class="g-cell check frozen"
							class:frozen-last={lastSticky === 'check'}
							style={`left: ${GUTTER_WIDTH}px`}
							role="gridcell"
							tabindex="-1"
							aria-colindex={1}
						></div>
					{/if}
					{#each columns as col, c (col.key)}
						{@const sticky = frozenLefts[c]}
						{@const frozenLast =
							sticky != null && c === Math.min(Math.max(0, frozen), columns.length) - 1}
						{@const inRange =
							selRange != null &&
							selRange.rowStart <= newRowVisual &&
							newRowVisual <= selRange.rowEnd &&
							selRange.colStart <= c &&
							c <= selRange.colEnd}
						{@const isFocus =
							inRange &&
							selRange!.rowStart === newRowVisual &&
							selRange!.rowEnd === newRowVisual &&
							selRange!.colStart === c &&
							selRange!.colEnd === c}
						{@const errText = newErrors.get(col.key)}
						{@const value = newCellValue(col.key)}
						{@const hasValue = value !== undefined && value !== null && value !== ''}
						{@const isEditing = editing?.rowId === null && editing?.c === c}
						{@const showTip = errText != null && tipHover?.rowId === null && tipHover?.c === c}
						<div
							class="g-cell new-cell {colAlign(col)}"
							class:frozen={sticky != null}
							class:frozen-last={frozenLast}
							class:in-range={inRange && !isFocus}
							class:focused={isFocus}
							class:cell-error={errText != null}
							class:editing={isEditing}
							style={sticky != null ? `left: ${sticky}px` : ''}
							role="gridcell"
							tabindex="-1"
							aria-selected={inRange}
							aria-colindex={c + 1}
							data-row={newRowVisual}
							data-col={c}
							onmousedown={(e) => cellMouseDown(null, c, e)}
							onmouseenter={(e) => cellMouseEnter(null, c, e)}
							onmouseleave={() => cellMouseLeave(null, c)}
							ondblclick={() => openEditor(null)}
						>
							{#if isEditing}
								<CellEditor
									field={newFieldFor(col)!}
									label={col.label}
									{value}
									seed={editing!.seed}
									{driver}
									oncommit={handleEditorCommit}
									oncancel={handleEditorCancel}
									bind:this={editorApi}
								/>
							{:else if draftActive && hasValue}
								<FieldValue
									{value}
									fieldType={newFieldFor(col)?.type ?? null}
									fieldDef={newFieldFor(col)}
									fetchArtifact={fetchArtifact ?? resolveArtifact}
								>
									{#snippet referenceCell(ref, fd)}
										<Capsule
											{driver}
											reference={ref}
											qualifiedDoctype={fd?.doctype}
											onreferenceclick={onReferenceClick}
										/>
									{/snippet}
								</FieldValue>
							{:else if newMissingKeys.has(col.key) && newDirty}
								<!-- The invalid state's inline cue: the row stages values
								     but cannot create until the required field is named
								     (the design's "created once named"). -->
								<span class="new-hint new-hint-missing">
									{m.grid_new_row_missing({ field: col.label ?? col.key })}
								</span>
							{:else if c === newPromptCol && draftActive && !newDirty}
								<span class="new-hint">
									{m.grid_new_row_prompt({ doctype: newRowLabel })}
								</span>
							{/if}
							{#if showTip && errText}
								<span class="error-tip" use:portalFloater={{}}>{errText}</span>
							{/if}
						</div>
					{/each}
				</div>
			{/if}

			<!-- body — the visible slice of the buffer, spacers keep the scroll -->
			<div class="rows-area">
				<div class="g-spacer" style={`height: ${startIdx * ROW_HEIGHT}px`}></div>
				{#each rows.slice(startIdx, endIdx) as item, i (rowKey(item))}
					{@const r = startIdx + i}
					{@const rowId = rowKey(item)}
					<div
						class="g-row"
						class:g-created={rowId === justCreatedId}
						class:filter-dim={filteredIds.has(rowId)}
						role="row"
						aria-rowindex={r + 1}
					>
						<div
							class="g-cell gutter frozen"
							class:frozen-last={lastSticky === 'gutter'}
							class:gutter-error={errorRows.has(rowId)}
							style="left: 0"
							role="gridcell"
							tabindex="-1"
							title={rowErrorTitle(rowId) ??
								(filteredIds.has(rowId) ? m.grid_hidden_by_filter() : undefined)}
							onmouseenter={() => (gutterHover = rowId)}
							onmouseleave={() => {
								if (gutterHover === rowId) gutterHover = null;
							}}
							onmousedown={(e) => gutterMouseDown(rowId, e)}
						>
							{#if savingRows.has(rowId)}
								<span class="gutter-spin"></span>
							{:else if onRowClick && gutterHover === rowId}
								<!-- The row's mouse path to the peek drawer — the same
								     handler Enter and Space take. A compact centered
								     target: the gutter around it keeps the row-select
								     drag. -->
								<button
									type="button"
									class="gutter-open"
									tabindex="-1"
									aria-label={m.grid_open_record_aria()}
									title={m.grid_open_record_aria()}
									onmousedown={(e) => {
										// Not a selection target: keep the press out of
										// the gutter's row-select handler, and keep the
										// pointer's focus inside the grid (the same rule
										// the data cells follow).
										e.stopPropagation();
										e.preventDefault();
									}}
									onclick={() => onRowClick?.(item)}
								>
									<Maximize2 size={12} strokeWidth={2} aria-hidden="true" />
								</button>
							{:else}
								{r + 1}
							{/if}
						</div>
						{#if selectable}
							<div
								class="g-cell check frozen"
								class:frozen-last={lastSticky === 'check'}
								style={`left: ${GUTTER_WIDTH}px`}
								role="gridcell"
								tabindex="-1"
								aria-colindex={1}
								onmousedown={(e) => {
									// Same rule as the data cells — the checkbox never keeps
									// the pointer's focus; the cell takes it.
									e.preventDefault();
									e.currentTarget.focus();
								}}
							>
								<Checkbox.Root
									checked={checkedSet.has(rowId)}
									onclick={(e) => {
										// Fully controlled: skip bits-ui's internal toggle so the row
										// state follows the `selected` prop.
										e.preventDefault();
										onSelect?.(rowId);
									}}
									class="cbx"
									aria-label={m.table_select_row_aria()}
								/>
							</div>
						{/if}
						{#each columns as col, c (col.key)}
							{@const sticky = frozenLefts[c]}
							{@const frozenLast =
								sticky != null && c === Math.min(Math.max(0, frozen), columns.length) - 1}
							{@const inRange =
								selRange != null &&
								selRange.rowStart <= r &&
								r <= selRange.rowEnd &&
								selRange.colStart <= c &&
								c <= selRange.colEnd}
							{@const isFocus =
								inRange &&
								selRange!.rowStart === r &&
								selRange!.rowEnd === r &&
								selRange!.colStart === c &&
								selRange!.colEnd === c}
							{@const cellEntry = pendingFor(rowId, col.key)}
							{@const isEditing = editing?.rowId === rowId && editing?.c === c}
							{@const showTip =
								cellEntry?.status === 'error' && tipHover?.rowId === rowId && tipHover?.c === c}
							<div
								class="g-cell {colAlign(col)}"
								class:frozen={sticky != null}
								class:frozen-last={frozenLast}
								class:in-range={inRange && !isFocus}
								class:focused={isFocus}
								class:computed={isComputed(col)}
								class:saving={cellEntry?.status === 'saving'}
								class:cell-error={cellEntry?.status === 'error'}
								class:cell-fading={cellEntry?.fading === true}
								class:stale={isComputed(col) && savingRows.has(rowId)}
								class:editing={isEditing}
								style={sticky != null ? `left: ${sticky}px` : ''}
								role="gridcell"
								tabindex="-1"
								aria-selected={inRange}
								aria-colindex={c + 1}
								data-row={r}
								data-col={c}
								onmousedown={(e) => cellMouseDown(rowId, c, e)}
								onmouseenter={(e) => cellMouseEnter(rowId, c, e)}
								onmouseleave={() => cellMouseLeave(rowId, c)}
								ondblclick={() => openEditor(null)}
							>
								{#if isEditing}
									<CellEditor
										field={fieldFor(col)!}
										label={col.label}
										value={(item as Record<string, unknown>)[col.key]}
										seed={editing!.seed}
										{driver}
										oncommit={handleEditorCommit}
										oncancel={handleEditorCancel}
										bind:this={editorApi}
									/>
								{:else}
									{@render dataCell(item, col, rowId, c)}
								{/if}
								{#if showTip && cellEntry}
									<span class="error-tip" use:portalFloater={{}}>{cellEntry.message}</span>
								{/if}
							</div>
						{/each}
					</div>
				{/each}
				<div class="g-spacer" style={`height: ${(rows.length - endIdx) * ROW_HEIGHT}px`}></div>
				<div class="g-sentinel" bind:this={sentinelEl} aria-hidden="true"></div>
				{#if loadingMore}
					<div class="g-loading-more" role="status">
						<span class="gutter-spin"></span>
					</div>
				{/if}
				{#if !loading && !error && rows.length === 0}
					<div class="g-empty">{m.table_records_empty()}</div>
				{/if}
			</div>

			<!-- back to top — floats above the bottom edge, docks at the end -->
			{#if showBackTop}
				<div class="back-top-holder">
					<button type="button" class="back-top" onclick={backToTop}>
						{m.grid_back_to_top()}
					</button>
				</div>
			{/if}
		</div>
	</div>

	{#if loading && rows.length === 0}
		<div class="grid-loading">{m.common_loading()}</div>
	{/if}

	{#if totalRows != null}
		<div class="tfoot">
			{#if totalRows > 0}
				<span>
					{#if totalCapped}
						{m.grid_rows_total_capped({ count: fmtNum(totalRows) })}
					{:else}
						{m.grid_rows_total({ count: fmtNum(totalRows) })}
					{/if}
					{#if selectable && (selected?.size ?? 0) > 0}
						· {m.table_selected_count({ count: selected?.size ?? 0 })}
					{/if}
				</span>
				{#if selStats}
					<span class="sel-chip">
						<span class="sel-cells">{m.grid_range_cells({ count: selStats.cells })}</span>
						{#if selStats.intSum != null}
							<span class="sel-stat">
								{aggLabel('sum')} <span class="mono">{fmtNum(selStats.intSum)}</span>
							</span>
						{/if}
						{#if selStats.intAvg != null}
							<span class="sel-stat">
								{aggLabel('avg')}
								<span class="mono">{fmtNum(Math.round(selStats.intAvg * 10) / 10)}</span>
							</span>
						{/if}
						{#if selStats.moneyText}
							<span class="sel-stat"><span class="mono">{selStats.moneyText}</span></span>
						{/if}
					</span>
				{/if}
			{/if}

			<span class="sp"></span>
		</div>
	{/if}
</div>

{#snippet dataCell(item: T, col: GridColumn, rowId: string, c: number)}
	{@const value = (item as Record<string, unknown>)[col.key]}
	{@const field = fieldFor(col)}
	{@const writable = cellWritable(item, col)}
	<FieldValue
		{value}
		fieldType={field?.type ?? null}
		fieldDef={field}
		detectIsoDates
		fetchArtifact={fetchArtifact ?? resolveArtifact}
	>
		{#snippet referenceCell(ref, fd)}
			{#if SYSTEM_ACTOR_KEYS.has(col.key) && isMachinePrincipal(ref)}
				<!-- A machine principal (`system`, `system:rollback`, …) is not an
				     `iam.Account` row — render the localized label, never a capsule. -->
				<span class="cell-text">{m.common_system()}</span>
			{:else}
				<Capsule
					{driver}
					reference={ref}
					qualifiedDoctype={fd?.doctype}
					onreferenceclick={onReferenceClick}
				/>
			{/if}
		{/snippet}
		{#snippet enumCell(v)}
			{@const entry = field?.values?.find((e) => e.key === v) ?? null}
			{@const enumLabel = entry?.label ?? humanize(String(v))}
			{@const enumColor = entry?.color ?? hashColor(String(v))}
			<!-- The dot + tint carry the declared colour; the label stays in the
				theme ink so the chip passes AA on light and dark (a raw enum
				colour on the 14% tint can sit under 4.5:1 — the Table's shared
				snippet has the same latent issue, untripped by its fixtures). -->
			<span
				class="cell-enum"
				style={`background: color-mix(in srgb, ${enumColor} 14%, transparent);`}
			>
				<span class="cell-enum-dot" style={`background: ${enumColor}`}></span>
				{enumLabel}
			</span>
		{/snippet}
		{#snippet booleanCell(v)}
			{#if writable}
				<!-- The Table's inline toggle, generalized: the flip IS the
					write — no edit mode, one queued PATCH, optimistic. -->
				<button
					type="button"
					class="cell-bool"
					class:on={v === true}
					aria-pressed={v === true}
					aria-label={m.table_bool_toggle_aria({ field: col.label ?? col.key })}
					title={m.table_bool_toggle_aria({ field: col.label ?? col.key })}
					disabled={pendingFor(rowId, col.key)?.status === 'saving'}
					onclick={() => flipBoolean(rowId, c)}
				>
					{v === true ? '✓' : '✕'}
				</button>
			{:else}
				<span class="cell-bool" class:on={v === true} title={String(v)}>
					{v === true ? '✓' : '✕'}
				</span>
			{/if}
		{/snippet}
		{#snippet plainCell(v)}
			<span class="cell-text">{String(v)}</span>
		{/snippet}
	</FieldValue>
{/snippet}

<style>
	/* Fill chain: the list-view host gives the grid its height on the grid
	   surface. The toolbar and the footer keep their content height. The row
	   frame takes the rest, and its rows scroll inside. Outside a flex column
	   parent (stories), flex does nothing and the grid keeps content height. */
	.grid-wrap {
		display: flex;
		flex-direction: column;
		gap: 0;
		min-width: 0;
		min-height: 0;
		flex: 1;
	}

	.grid-error {
		padding: 10px 16px;
		color: var(--danger);
		font-size: 13px;
	}

	/* The refresh chip — rows created elsewhere while the buffer holds. */
	.grid-stale {
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 6px 16px;
		font-size: 12.5px;
		color: var(--text-2);
		background: var(--accent-weak);
		border-bottom: 1px solid var(--border);
	}

	.grid-stale .stale-count {
		font-weight: 600;
		color: var(--text);
	}

	.grid-stale .stale-refresh {
		border: 0;
		background: none;
		font: inherit;
		font-weight: 600;
		color: var(--accent-ink);
		cursor: pointer;
		padding: 0;
	}

	.grid-stale .stale-refresh:hover {
		text-decoration: underline;
	}

	.grid-loading {
		padding: 24px;
		color: var(--text-3);
		font-size: 13px;
	}

	.grid-scroll {
		overflow: auto;
		max-width: 100%;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
	}

	.grid {
		display: inline-block;
		min-width: 100%;
		outline: none;
		position: relative;
	}

	.g-row {
		display: grid;
		grid-template-columns: var(--grid-cols);
		width: max-content;
		min-width: 100%;
	}

	/* The virtualized slice's scroll spacers and the sentinel. */
	.rows-area,
	.g-spacer,
	.g-sentinel {
		min-width: 100%;
	}

	.g-sentinel {
		height: 1px;
	}

	.g-loading-more {
		height: var(--row-h);
		display: flex;
		align-items: center;
		justify-content: center;
		color: var(--text-3);
	}

	/* ── Cells ── */

	.g-cell {
		height: var(--row-h);
		box-sizing: border-box;
		padding: 0 12px;
		display: flex;
		align-items: center;
		gap: 8px;
		border-right: 1px solid var(--border);
		border-bottom: 1px solid var(--border);
		font-size: 13.5px;
		color: var(--text);
		white-space: nowrap;
		overflow: hidden;
		position: relative;
		user-select: none;
		min-width: 0;
		background: var(--surface);
	}

	.g-cell.right {
		justify-content: flex-end;
	}

	.g-cell.center {
		justify-content: center;
	}

	/* numerics read as data — tabular digits keep the column aligned */
	.g-cell.right :global(*) {
		font-variant-numeric: tabular-nums;
	}

	.g-cell.frozen {
		position: sticky;
		z-index: 2;
	}

	/* The frozen stack's drop shadow — layered hard-edge bands, not one
	   blurred box-shadow: a blur fades at every cell's top and bottom
	   corners, and the row-high bumps read as one seam per row. Zero-blur
	   bands stay full cell height, so adjacent rows tile into one flat ramp
	   (2px steps, 0.03 each, compounding toward the stack). */
	.g-cell.frozen-last {
		box-shadow:
			inset -1px 0 0 var(--border-strong),
			8px 0 0 rgba(16, 24, 40, 0.03),
			6px 0 0 rgba(16, 24, 40, 0.03),
			4px 0 0 rgba(16, 24, 40, 0.03),
			2px 0 0 rgba(16, 24, 40, 0.03);
	}

	/* ── Gutter / checkbox ── */

	.gutter {
		justify-content: center;
		color: var(--text-3);
		font-family: var(--font-mono);
		font-size: 12px;
		background: var(--surface-2);
		padding: 0;
		cursor: default;
	}

	/* The gutter's open button — hover swaps the line number for it. A
	   compact centered target: the gutter around it keeps the row-select
	   drag. */
	.gutter-open {
		position: absolute;
		inset: 0;
		margin: auto;
		width: 24px;
		height: 24px;
		display: inline-flex;
		align-items: center;
		justify-content: center;
		padding: 0;
		border: 0;
		border-radius: 6px;
		background: transparent;
		color: var(--text-2);
		cursor: pointer;
	}

	.gutter-open:hover {
		background: var(--surface-3, var(--sunken));
		color: var(--text);
	}

	.gutter-open:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 0;
	}

	.check {
		justify-content: center;
		padding: 0;
		background: var(--surface-2);
	}

	/* ── Header ── */

	/* The whole header row sticks — a sticky cell can never escape its
	   parent row's 38px box, so the old per-cell `top: 0` stick was a
	   no-op and the headers scrolled away. The frozen cells keep their
	   horizontal stick from the generic `.g-cell.frozen` rule. */
	.g-head {
		position: sticky;
		top: 0;
		z-index: 3;
		background: var(--surface-2);
	}

	.g-head .g-cell {
		height: 38px;
		font-size: 11.5px;
		letter-spacing: 0.06em;
		text-transform: uppercase;
		color: var(--text-2);
		font-weight: 600;
		background: var(--surface-2);
	}

	.g-head .g-cell.frozen {
		z-index: 4;
	}

	.head-label {
		overflow: hidden;
		text-overflow: ellipsis;
		min-width: 0;
		flex: 0 1 auto;
	}

	.head-sort {
		background: none;
		border: 0;
		padding: 0;
		margin: 0;
		font: inherit;
		color: inherit;
		letter-spacing: inherit;
		text-transform: inherit;
		cursor: pointer;
		display: flex;
		align-items: center;
		gap: 4px;
		min-width: 0;
	}

	.head-sort:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
		border-radius: 2px;
	}

	.sort-arrow {
		color: var(--accent-ink);
		font-size: 10px;
		flex: 0 0 auto;
		line-height: 1;
	}

	.fx {
		font-family: var(--font-mono);
		font-size: 10px;
		color: var(--accent-ink);
		border: 1px solid var(--accent-weak);
		border-radius: 4px;
		padding: 0 4px;
		text-transform: none;
		letter-spacing: 0;
		flex-shrink: 0;
	}

	/* ── Column resize ── */

	/* The drag handle sits inside the cell (overflow clips anything past
	   the border) — a generous strip at the right edge of every header. */
	.col-resizer {
		position: absolute;
		top: 0;
		right: 0;
		width: 9px;
		height: 100%;
		cursor: col-resize;
		touch-action: none;
		z-index: 1;
	}

	/* The affordance — a thin line that wakes on hover and stays lit for
	   the column being dragged. */
	.col-resizer::after {
		content: '';
		position: absolute;
		top: 10px;
		bottom: 10px;
		right: 3px;
		width: 2px;
		border-radius: 1px;
		background: transparent;
	}

	.col-resizer:hover::after,
	.col-resizer.active::after {
		background: var(--border-strong);
	}

	/* While a drag runs the whole grid keeps the resize cursor and drops
	   any selection the pointer crosses. */
	.grid.col-resizing {
		cursor: col-resize;
		user-select: none;
	}

	/* ── Body ── */

	.g-row:not(.g-head):not(.g-new-pending) .g-cell:hover {
		background: var(--surface-2);
	}

	/* The failed row's gutter keeps its danger tint under the pointer — the
	   failure signal outranks the hover feedback there. */
	.g-row:not(.g-head) .g-cell.gutter.gutter-error:hover {
		background: var(--danger-weak);
	}

	/* A created row the active filter excludes — visible but dimmed until
	   the next rebuild re-asks the server (the gutter names the reason). */
	.g-row.filter-dim .g-cell {
		opacity: 0.45;
	}

	/* The just-created row's brief highlight (R3) — one ease out, then the
	   row reads like every other. */
	.g-row.g-created .g-cell {
		animation: created-flash 1.6s ease-out;
	}

	@keyframes created-flash {
		0% {
			background: var(--accent-weak);
		}
		100% {
			background: var(--surface);
		}
	}

	.g-cell.in-range {
		background: var(--accent-weak);
	}

	.g-cell.focused {
		box-shadow: inset 0 0 0 2px var(--accent);
		z-index: 1;
	}

	/* The grid paints its own focus indicator (the `focused` ring above).
	   The user-agent outline would add a second ring — on the focused cell,
	   or on whatever inner control an earlier press left focused — and that
	   UA ring only paints while the window is focused, so it reads as a
	   stray highlight that comes and goes. */
	.g-cell:focus-visible {
		outline: none;
	}

	.g-cell.computed {
		color: var(--text-2);
	}

	/* ── Editing states ── */

	/* A cell with a write in flight dims — the value is not settled yet. */
	.g-cell.saving {
		opacity: 0.55;
	}

	/* ── Gutter commit status ── */

	/* The gutter is the row's commit-status column: the number yields to a
	   spinner while a write flies, and reads danger when the write failed
	   (the failing cells carry the frames and the tooltip). The spinner
	   copies the DeployPanel's — slowed, not stopped, under reduced motion. */
	.gutter-spin {
		width: 12px;
		height: 12px;
		border: 2px solid var(--border-strong);
		border-top-color: var(--accent-ink);
		border-radius: 50%;
		animation: gutter-spin 0.7s linear infinite;
	}

	@keyframes gutter-spin {
		to {
			transform: rotate(360deg);
		}
	}

	.g-cell.gutter.gutter-error {
		background: var(--danger-weak);
		color: var(--danger);
	}

	@media (prefers-reduced-motion: reduce) {
		.gutter-spin {
			animation-duration: 1.4s;
		}
	}

	/* A rejected cell keeps the typed value under an error frame; the
		floating failure label carries the 422's message. */
	.g-cell.cell-error {
		box-shadow: inset 0 0 0 2px var(--danger);
	}

	/* The failing cell's reason — a floating label near the cell. It shows
	   only while the pointer sits on the failing cell, and hides the moment
	   the pointer leaves (the frame stays). Text renders through the
	   validation catalogue when the 422 names the field. The panel portals to
	   the document body with the pickers' viewport-aware placement — a short
	   grid's scroll box would cut it, and the tip follows a hover (it hides
	   on scroll), so the inline floaters' scroll-with-the-grid rule does not
	   apply to it. */
	.error-tip {
		max-width: 280px;
		padding: 6px 10px;
		border: 1px solid var(--danger);
		border-radius: var(--r-sm);
		background: var(--surface);
		box-shadow: var(--sh-1);
		color: var(--danger);
		font-size: 12px;
		line-height: 1.45;
		white-space: normal;
		text-align: left;
		pointer-events: none;
	}

	/* A paste mark's fade phase — the frame eases out over the fade window
		(after the hold) and the entry drops when it ends. The frame still
		appears instantly: the transition lives on the fading state only.
		base.css already stills every transition under reduced motion. */
	.g-cell.cell-error.cell-fading {
		box-shadow: inset 0 0 0 2px transparent;
		transition: box-shadow var(--mark-fade-ms, 3000ms) ease;
	}

	/* Computed cells dim while a source cell in their row saves — the value
		they show is about to go stale; the PATCH response refreshes it. */
	.g-cell.stale {
		opacity: 0.45;
	}

	/* The open editor: the cell stops clipping so the pickers' panels show,
	and the frame rises above the frozen columns. */
	.g-cell.editing {
		overflow: visible;
		z-index: 20;
	}

	.g-cell.editing.frozen {
		z-index: 20;
	}

	/* Writable booleans read as buttons — the flip is one click. */
	button.cell-bool {
		cursor: pointer;
		border: 0;
		background: none;
		font: inherit;
		padding: 0;
	}

	button.cell-bool:disabled {
		cursor: default;
		opacity: 0.6;
	}

	/* ── Draft new-row line ── */

	/* The dormant ghost row invites the staging click — the pointer cursor
	   marks the whole line; the hover tint comes from the body rule above. */
	.g-new-dormant .g-cell {
		cursor: pointer;
	}

	/* The `+` gutter carries the create affordance colour. */
	.new-gutter {
		color: var(--accent-ink);
		font-size: 15px;
	}

	/* Draft values read one step dimmer than real data — they are what the
	   create will send, not what the collection holds. */
	.new-cell {
		color: var(--text-2);
	}

	.new-hint {
		font-style: italic;
		color: var(--text-3);
		font-size: 13px;
		overflow: hidden;
		text-overflow: ellipsis;
	}

	/* The missing-required hint sits on the blocking cell — danger ink. */
	.new-hint-missing {
		color: var(--danger);
	}

	/* A create in flight dims the whole line — the values are not settled. */
	.g-new-creating .g-cell {
		opacity: 0.55;
	}

	/* The unsaved line reads red: the draft is staged but the row does not
	   exist yet (the required gate, a create in flight, or a refused 422
	   holds it). The faint danger tint sits on every cell, and it drops
	   when the create lands or Esc clears the draft. This rule sits after
	   `.in-range` above, so the red wins the specificity tie when the
	   pending line sits inside a selection range. */
	.g-new-pending .g-cell {
		background: var(--danger-weak);
	}

	.g-new-pending .new-gutter {
		color: var(--danger);
	}

	/* ── Back to top ── */

	/* A zero-height sticky holder at the content's end: pinned near the
	   bottom edge while the buffer scrolls, docking at its natural spot at
	   the end.
	   `align-items: flex-start` keeps the button content-sized — the default
	   stretch would clamp it to the holder's zero height and the label
	   would overflow the pill. */
	.back-top-holder {
		position: sticky;
		bottom: 8px;
		height: 0;
		display: flex;
		align-items: flex-start;
		justify-content: flex-end;
		padding-right: 16px;
		pointer-events: none;
		z-index: 5;
	}

	.back-top {
		pointer-events: auto;
		border: 1px solid var(--border);
		border-radius: 999px;
		background: var(--surface);
		box-shadow: var(--sh-1);
		color: var(--text-2);
		font-size: 12px;
		font-weight: 600;
		padding: 5px 12px;
		cursor: pointer;
	}

	.back-top:hover {
		color: var(--text);
	}

	/* ── Cell content (the FieldValue reuse) ── */

	.cell-enum {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		padding: 2px 10px;
		border-radius: 999px;
		font-size: 12.5px;
		font-weight: 600;
		color: var(--text);
	}

	.cell-enum-dot {
		width: 6px;
		height: 6px;
		border-radius: 50%;
	}

	.cell-bool {
		width: 18px;
		height: 18px;
		border-radius: 4px;
		display: inline-flex;
		align-items: center;
		justify-content: center;
		font-size: 11px;
		font-weight: 700;
		color: var(--text-3);
	}

	.cell-bool.on {
		background: var(--ok);
		color: var(--ok-ink);
	}

	/* ── Footer ── */

	.tfoot {
		display: flex;
		align-items: center;
		gap: 12px;
		padding: 10px 12px;
		border-top: 1px solid var(--border);
		font-size: 12.5px;
		color: var(--text-2);
		flex-wrap: wrap;
	}

	.tfoot .sp {
		flex: 1;
	}

	.sel-chip {
		display: inline-flex;
		align-items: center;
		gap: 14px;
		padding: 3px 10px;
		border-radius: var(--r-sm);
		background: var(--accent-weak);
		color: var(--text);
		font-size: 12px;
	}

	.sel-cells {
		color: var(--accent-ink);
		font-weight: 600;
	}

	.sel-stat {
		display: inline-flex;
		align-items: center;
		gap: 4px;
	}

	.sel-stat .mono,
	.mono {
		font-family: var(--font-mono);
		font-size: 12px;
	}

	/* ── Checkbox (shared with the table) ── */

	:global(.cbx) {
		width: 15px;
		height: 15px;
		border: 1.5px solid var(--border-strong);
		border-radius: 4px;
		display: inline-flex;
		align-items: center;
		justify-content: center;
		vertical-align: middle;
		background: var(--surface);
		cursor: pointer;
		padding: 0;
		font: inherit;
		color: inherit;
	}

	:global(.cbx[data-state='checked']),
	:global(.cbx[data-state='indeterminate']) {
		background: var(--accent);
		border-color: var(--accent);
		color: var(--on-accent);
	}
</style>
