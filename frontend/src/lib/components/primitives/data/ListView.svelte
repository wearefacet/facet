<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { DataSource, DocumentRef } from '$lib/datasource/interface.js';
	import type { CollectionSurface, CollectionView } from '$lib/collectionView/types.js';
	import { page } from '$app/state';
	import { setSearchParams } from '$lib/utils/searchParams.js';
	import {
		isSortableField,
		humanize,
		type ActionDef,
		type DoctypeDef
	} from '$lib/doctype/types.js';
	import {
		parentColumnFieldDef,
		SYSTEM_ACTOR_FIELD_DEFS,
		SYSTEM_TIMESTAMP_FIELD_DEFS
	} from '$lib/doctype/filters.js';
	import { resolveColumnLabel } from '$lib/doctype/columnLabel.js';
	import Table from '$lib/table/Table.svelte';
	import Grid from '$lib/grid/Grid.svelte';
	import Calendar from '$lib/calendar/Calendar.svelte';
	import Kanban from '$lib/kanban/Kanban.svelte';
	import type {
		Column,
		ColumnMoveEvent,
		SelectedActionsArgs,
		SortState,
		ToolbarActionsArgs
	} from '$lib/table/types.js';
	import type { GridColumn } from '$lib/grid/types.js';
	import IconButton from '$lib/components/primitives/actions/IconButton.svelte';
	import Tabs from '$lib/components/primitives/navigation/Tabs.svelte';
	import CollectionViewEditor from './CollectionViewEditor.svelte';
	import CollectionViewStarter from './CollectionViewStarter.svelte';
	import RestoreButton from './RestoreButton.svelte';
	import ActionArgsDialog, {
		argControl
	} from '$lib/components/features/document-view/ActionArgsDialog.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import { isSystemDomain } from '$lib/systemDomains.js';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import QuickViewHost from '$lib/components/primitives/surfaces/QuickViewHost.svelte';
	import { collectionViewsCache } from '$lib/datasource/clientCache.js';
	import { can } from '$lib/permissions.svelte';
	import { toast } from '$lib/toast.svelte.js';
	import { errorMessage } from '$lib/datasource/bannerError.js';
	import { confirm } from '$lib/confirm.svelte';
	import { getPinnedCollectionViews, togglePinnedCollectionView } from '$lib/settings.svelte.js';
	import { collectionViewDeepLinkSlugs } from '$lib/collectionView/slug.js';
	import { dropUnknownFilter } from '$lib/collectionView/config.js';
	import {
		loadViewState,
		updateViewState,
		viewStateStorageKey
	} from '$lib/collectionView/viewState.js';

	let {
		driver,
		doctype,
		parentDocId,
		active = $bindable(0),
		pageSize = 25,
		/** Account id of the current user — needed to create personal views. */
		viewerId,
		/**
		 * Trash mode: list tombstones (`?deleted=true`) instead of live rows and
		 * render a Restore action per row. The owning page derives this from the
		 * `?deleted=` URL param (a mode, not a saved view). Defaults to the
		 * live listing.
		 */
		includeDeleted = false,
		/**
		 * Render the `core.CollectionView` tab strip. `false` gives a plain
		 * doctype listing: no tabs, no saved-view CRUD affordances, columns
		 * always from the doctype's fallback rule (or `plainColumns`). For admin
		 * surfaces that standardize on one surface (e.g.
		 * `/Configure/access/accounts` on the table, `/Configure/currencies` on
		 * the grid).
		 */
		showTabs = true,
		/**
		 * Surface rendered by a tab-less listing (`showTabs={false}`). `table`
		 * (default) or `grid`; ignored when tabs render, since the saved views
		 * pick their own surface. Trash mode always falls back to the table —
		 * tombstone rows cannot edit.
		 */
		plainSurface = 'table',
		/**
		 * Initial sort of a tab-less grid (`plainSurface="grid"`), in the
		 * `ListParams.sort` format (`-` prefix = descending). The default is
		 * newest-updated first, the listing norm. Ignored when tabs render or on
		 * the table surface.
		 */
		plainGridSort = ['-updated_at'],
		/**
		 * Explicit column keys of a tab-less listing, in render order. The
		 * remaining declared fields (fallback order, actor columns last) follow.
		 * A key the doctype no longer declares is dropped. `undefined` (default)
		 * keeps the pure fallback rule.
		 */
		plainColumns = undefined,
		/**
		 * Callback invoked to toggle a pinned view. When omitted the component
		 * reads and writes the settings store directly; inject it (together with
		 * `pinnedViewIds`) to control persistence externally (e.g. stories).
		 */
		onTogglePin = null,
		/**
		 * CollectionView projection ids the user pinned. Only read when
		 * `onTogglePin` is provided — otherwise the settings store is the live
		 * source of truth.
		 */
		pinnedViewIds = [],
		/**
		 * Bump to force a listing refetch (e.g. after an import job lands).
		 * The value rides the `datasource` derivation, so each change swaps the
		 * wrapper identity and the `Table` reloads from the backend.
		 */
		refreshSignal = 0,
		/**
		 * Initial filter map for the listing (`field__op` → value) — e.g. parsed
		 * from `filters[...]` URL params by the owning page (B-376). Forwarded
		 * to the `Table`; toolbar edits then own the map until the prop changes.
		 */
		filters = {},
		/**
		 * Override the localStorage key the table persists its manual state
		 * (sort, filters, rows-per-page) under. `undefined` (default) mints the
		 * key from the parent doctype, the active collection view, and the
		 * trash mode (`viewStateStorageKey`); `null` disables persistence —
		 * stories that drive sort or filter interactions pass `null` so a
		 * repeated run always starts clean.
		 */
		persistKey = undefined,
		/** Right-aligned action affordances rendered beside the table toolbar's filters. */
		toolbarActions,
		/**
		 * Override the QuickView peek's "open full page" target. When set, the
		 * peek's external-link affordance and the Enter shortcut navigate to
		 * `detailHref(def, id)` instead of the live `/{domain}/{doctype}/{id}`
		 * show route — e.g. the accounts listing points at the Configure account
		 * detail so opening an account keeps the Configure shell.
		 */
		detailHref = undefined
	}: {
		/**
		 * Driver used to (a) fetch the `core.CollectionView` children of the
		 * parent `core.DocType` projection and (b) feed the document listing
		 * `Table` (including reference-filter comboboxes). Any `DataDriver`
		 * works — `MockDataDriver` in Storybook, `DocumentDataDriver` in the app.
		 */
		driver: DataDriver;
		/** The doctype being listed (drives fallback columns + the listing source). */
		doctype: DoctypeDef;
		/** Projection id of the parent `core.DocType` (e.g. `"crm.Deal"`). */
		parentDocId: string;
		/** Index of the currently active view tab. */
		active?: number;
		/** Rows per page, forwarded to the `Table`. */
		pageSize?: number;
		/** Account id of the current user — set as `owner_id` for personal views. */
		viewerId?: string;
		/** Trash mode — list tombstones and render a Restore action per row. */
		includeDeleted?: boolean;
		/** Render the saved-view tab strip. `false` = plain fallback-columns listing. */
		showTabs?: boolean;
		/** Surface of a tab-less listing: `table` (default) or `grid`. */
		plainSurface?: 'table' | 'grid';
		/** Initial sort of a tab-less grid, in the `ListParams.sort` format. */
		plainGridSort?: string[];
		/** Leading column keys of a tab-less listing, in render order. */
		plainColumns?: string[];
		/** Toggle a pinned view. When omitted, the settings store is used. */
		onTogglePin?: ((viewId: string) => void | Promise<void>) | null;
		/** CollectionView projection ids the user pinned. */
		pinnedViewIds?: string[];
		/** Bump to force a listing refetch (e.g. after an import job lands). */
		refreshSignal?: number;
		/** Initial filter map for the listing (`field__op` → value). */
		filters?: Record<string, unknown>;
		/** Override (or `null`-disable) the per-view localStorage state key. */
		persistKey?: string | null;
		/** Right-aligned action affordances rendered beside the table toolbar's
		 * filters. Forwarded to the `Table` unchanged; the snippet receives the
		 * table's current state (columns, compacted filters, sort). */
		toolbarActions?: import('svelte').Snippet<[ToolbarActionsArgs<Record<string, unknown>>]>;
		/** Override the QuickView peek's full-page target (see the prop doc). */
		detailHref?: (def: DoctypeDef, id: string) => string;
	} = $props();

	/**
	 * The `?view=` deep-link slugs for a saved view. The URL token comes from
	 * the view's name — runtime view ids are opaque ULIDs, so the id itself
	 * carries no slug (convention-following fixture ids keep answering to
	 * their id slug too). See `$lib/collectionView/slug.ts`.
	 */
	function viewSlugs(item: ViewItem): string[] {
		return collectionViewDeepLinkSlugs(item.id, item.data.name);
	}

	async function defaultTogglePin(viewId: string): Promise<void> {
		await togglePinnedCollectionView(viewId);
	}

	/** The pinned-id list — the live settings store by default, or the prop. */
	const effectivePinned = $derived(
		onTogglePin ? (pinnedViewIds ?? []) : getPinnedCollectionViews()
	);
	const togglePin = $derived(onTogglePin ?? defaultTogglePin);
	const isPinned = (viewId: string): boolean => effectivePinned.includes(viewId);

	interface ViewItem {
		/** Projection id (child route id) — needed for PATCH on edit. */
		id: string;
		/** The CollectionView content. */
		data: CollectionView;
	}

	let views = $state<ViewItem[]>([]);
	let loading = $state(true);
	/** Bumped after a create/update so the views `$effect` refetches. */
	let refreshKey = $state(0);
	/** When set, the views fetch resolves by selecting the tab with this name. */
	let focusName = $state<string | null>(null);
	/** When true, the next views fetch re-syncs `?view=` — after a delete the
	 * URL still names a view that no longer exists. */
	let resyncUrl = $state(false);

	// Fetch saved views as children of the parent core.DocType projection.
	// Errors are non-fatal: the listing degrades to the zero-views starter.
	//
	// The collection_view list goes through the 60s TTL cache so multiple tabs /
	// detail components listing the same doctype share one round-trip. After a
	// create/update, `handleSaved` invalidates the entry for this `parentDocId`
	// and bumps `refreshKey` to refetch.
	$effect(() => {
		// Touch `refreshKey` so this re-runs after a create/update.
		void refreshKey;
		// Tab-less mode: no saved views exist and none are fetched — the listing
		// renders the fallback columns straight away.
		if (!showTabs) {
			views = [];
			loading = false;
			return;
		}
		const d = driver;
		const pid = parentDocId;
		loading = true;
		let cancelled = false;
		collectionViewsCache
			.get(pid, async () => {
				// The nested child list route takes no `page` / `items` — it serves
				// the whole child collection (see `RestRoutes.render_child_list`).
				const res = await d
					.domain('core')
					.doctype('DocType')
					.doc(pid)
					.children<CollectionView>('collection_view')
					.list();
				return res.data.map((item) => ({ id: item.meta.id, data: item.data as CollectionView }));
			})
			.then((items) => {
				if (cancelled) return;
				views = items as unknown as ViewItem[];
				if (focusName != null) {
					const idx = views.findIndex((v) => v.data.name === focusName);
					if (idx >= 0) active = idx;
					focusName = null;
					// Reflect the just-focused tab in the URL so the deep-link matches —
					// the focus path bypasses `selectView`, so it would otherwise leave
					// the URL pointing at the previous view.
					syncUrlToActive();
				}
				if (resyncUrl) {
					// The delete removed the view the URL named — re-sync to the tab
					// the refetch left active.
					resyncUrl = false;
					syncUrlToActive();
				}
			})
			.catch(() => {
				if (cancelled) return;
				views = [];
			})
			.finally(() => {
				if (!cancelled) loading = false;
			});
		return () => {
			cancelled = true;
		};
	});

	// Tab descriptors — one per saved view. A doctype with zero views
	// renders the starter screen instead of a strip; no synthetic tab and
	// no DB row is ever created implicitly.
	const tabs = $derived(views.map((v) => ({ label: v.data.name })));

	// Clamp the active index when the view set changes (e.g. after a refetch
	// or a delete). Gated on `!loading`: on first mount `views` is empty so
	// `tabs` is empty — without this guard the clamp would reset a legitimate
	// parent-supplied `active` (e.g. active={1} for "Open") back to 0 before
	// the saved views arrive.
	$effect(() => {
		if (!loading && active > tabs.length - 1) active = 0;
	});

	// ── URL sync — `?view=<slug>` reflects and drives the active tab ───────
	//
	// The URL is the source of truth only when a `?view=` is present. This lets
	// a deep link (`/crm/Deal?view=open`) land on the right tab, and keeps the
	// browser back/forward in sync. When `?view=` is absent, the parent
	// `active` prop / click / `focusName` flow is left untouched — so stories
	// that pass `active={1}` (no router attached) keep working unchanged.
	$effect(() => {
		if (!showTabs) return;
		if (loading) return;
		const slug = page.url.searchParams.get('view');
		if (slug === null) return;
		// Zero views: no tab to select — the starter screen is the state. The
		// stale slug stays in the URL until the user creates a view.
		if (views.length === 0) return;

		const idx = views.findIndex((v) => viewSlugs(v).includes(slug));
		if (idx >= 0 && idx !== active) active = idx;
	});

	/**
	 * A tab-less listing rendered on the grid surface. Only the table and the
	 * grid are eligible: a tab-less listing has no saved view to carry a
	 * calendar or kanban config.
	 */
	const plainGrid = $derived(!showTabs && plainSurface === 'grid');

	/** The active view item, or null when no views exist (starter screen). */
	const activeItem = $derived(views[active] ?? null);
	/** Convenience: the active view data (or null). */
	const activeView = $derived(activeItem?.data ?? null);

	// The fill chain — the host `.listview` becomes a full-height flex column
	// for the surfaces that scroll their rows inside the frame (kanban, grid,
	// table). This mirrors the render branches in the template: the table
	// fills when the `{:else}` branch renders it — a table view, the
	// trash-mode grid fallback, or a tab-less listing. Loading, the
	// zero-views starter, and Calendar keep their content height.
	const tableFill = $derived(
		!loading &&
			!(showTabs && views.length === 0) &&
			!(activeView?.surface === 'calendar' && activeView.config?.calendar) &&
			!(activeView?.surface === 'kanban' && activeView.config?.kanban) &&
			!(activeView?.surface === 'grid' && !includeDeleted) &&
			!(plainGrid && !includeDeleted)
	);

	/**
	 * localStorage key both writable surfaces persist their manual state
	 * under — the table (sort, filters, rows-per-page) and the grid (toolbar
	 * filters, column widths) — per parent doctype, active collection view
	 * (`default` for the tab-less listings), and trash mode. `persistKey`
	 * overrides it; `null` disables persistence.
	 */
	const viewStateKey = $derived.by(() => {
		if (persistKey !== undefined) return persistKey;
		return viewStateStorageKey(
			parentDocId,
			activeItem?.id ?? 'default',
			includeDeleted ? 'deleted' : 'live'
		);
	});

	// Field types excluded from a saved view's implicit fallback columns
	// (a view whose `config.columns` is absent or empty) and from the
	// tab-less admin listings (`showTabs={false}`). Blob and non-scalar
	// types make poor columns; `longtext` is a primitive but too bulky.
	const skipTypes = new Set([
		'object',
		'array',
		'dictionary',
		'child',
		'data',
		'any',
		'file',
		'longtext',
		'secret'
	]);

	/** Fallback columns derived from the doctype's flat (top-level) fields.
	 *  An owned-child doctype (`member_of` set) appends the system parent
	 *  column — the one link back to the owning document the schema does
	 *  not carry — so a child's default listing always shows its parent.
	 *  Every listing then appends the system actor columns (`Created By` /
	 *  `Last Updated By`), so the creating and last-writing account show in
	 *  every collection view without per-view configuration. */
	function fallbackColumns(): Column<Record<string, unknown>>[] {
		const visible = doctype.fields.filter((f) => !skipTypes.has(f.type));
		const capped = visible.slice(0, 8);
		const cols: Column<Record<string, unknown>>[] = capped.map((f) => ({
			key: f.key,
			label: f.title ?? f.key,
			sortable: isSortableField(f)
		}));
		const parent = parentColumnFieldDef(doctype);
		if (parent) {
			cols.push({ key: parent.key, label: parent.title ?? parent.key, sortable: false });
		}
		for (const actor of SYSTEM_ACTOR_FIELD_DEFS) {
			cols.push({ key: actor.key, label: actor.title ?? actor.key, sortable: false });
		}
		if (plainColumns && plainColumns.length > 0) return leadWithPlainColumns(cols);
		return cols;
	}

	/**
	 * Reorder a tab-less listing's columns around the host's `plainColumns`
	 * keys: the named keys first in that order, then every other column the
	 * fallback rule produced, keeping its order. A key the doctype no longer
	 * declares never renders — the fallback rule only yields known keys, so a
	 * stale key matches nothing and drops out silently. A named system
	 * timestamp (`created_at` / `updated_at`) is not a doctype field and so
	 * never reaches the fallback rule; it is appended after the fallback
	 * columns, in the order the host named it.
	 */
	function leadWithPlainColumns(
		fallback: Column<Record<string, unknown>>[]
	): Column<Record<string, unknown>>[] {
		const byKey = new Map(fallback.map((c) => [c.key, c]));
		const lead: Column<Record<string, unknown>>[] = [];
		const trailing: Column<Record<string, unknown>>[] = [];
		const taken = new Set<string>();
		for (const key of plainColumns ?? []) {
			if (taken.has(key)) continue;
			const col = byKey.get(key);
			if (col) {
				lead.push(col);
				taken.add(key);
				continue;
			}
			const ts = SYSTEM_TIMESTAMP_FIELD_DEFS.find((f) => f.key === key);
			if (ts) {
				trailing.push({ key: ts.key, label: ts.title ?? ts.key, sortable: isSortableField(ts) });
				taken.add(key);
			}
		}
		const rest = fallback.filter((c) => !taken.has(c.key));
		return [...lead, ...rest, ...trailing];
	}

	/**
	 * True when the backend listing accepts the column key: a declared doctype
	 * field, a system timestamp / actor column, or the system `parent_id` column
	 * on an owned child. A key no longer in the schema (a republished doctype
	 * dropped it) is stale — the saved column is dropped rather than rendered
	 * empty. Mirrors the backend `CollectionViewGate.field_known?` rule.
	 */
	function columnKeyKnown(key: string): boolean {
		if (key === 'parent_id') return Boolean(doctype.member_of);
		return (
			doctype.fields.some((f) => f.key === key) ||
			SYSTEM_TIMESTAMP_FIELD_DEFS.some((f) => f.key === key) ||
			SYSTEM_ACTOR_FIELD_DEFS.some((f) => f.key === key)
		);
	}

	/**
	 * True when the backend list sort accepts the column key: a doctype
	 * field of a sortable type, or the system timestamp columns a saved
	 * view's config may carry. Unknown keys (removed fields) never sort —
	 * the backend answers `422 unknown_sort_field` for them.
	 */
	function isSortableColumnKey(key: string): boolean {
		const def =
			doctype.fields.find((f) => f.key === key) ??
			SYSTEM_TIMESTAMP_FIELD_DEFS.find((f) => f.key === key);
		return def !== undefined && isSortableField(def);
	}

	/** Columns shown in the active tab — from the view's config, or fallback.
	 * In trash mode a trailing Restore action column is appended.
	 *
	 * A saved column may carry no `label` — a view written by REST, an agent, or
	 * an import stores the key alone, while the editor resolves `key → title`
	 * before saving. `resolveColumnLabel` applies one rule at render time so both
	 * doors show the same header: `label ?? field.title ?? humanize(key)`.
	 *
	 * A saved column whose key is no longer a field (a republished doctype
	 * dropped it) is stale — it is dropped so a dead column never renders. When
	 * every saved column is stale, the listing falls back to the doctype's
	 * fields instead of an empty table.
	 *
	 * A saved view can repeat a column key (written by REST, an agent, or an
	 * import). The table and grid key columns by `key`, so keep the first. */
	const columns = $derived.by<Column<Record<string, unknown>>[]>(() => {
		const seen = new Set<string>();
		const cfg = activeView?.config?.columns?.filter((c) => {
			if (!columnKeyKnown(c.key) || seen.has(c.key)) return false;
			seen.add(c.key);
			return true;
		});
		const cols: Column<Record<string, unknown>>[] =
			cfg && cfg.length > 0
				? cfg.map((c) => ({
						key: c.key,
						label: resolveColumnLabel(doctype, c.key, c.label),
						width: c.width,
						sortable: isSortableColumnKey(c.key),
						// Inline boolean edit rides the view config; tombstone rows
						// cannot be updated, so trash mode never offers it.
						...(includeDeleted || c.editable !== true ? {} : { editable: true })
					}))
				: fallbackColumns();
		if (includeDeleted) {
			cols.push({
				key: '__restore',
				label: '',
				sortable: false,
				width: '180px',
				render: restoreCell
			});
		}
		return cols;
	});

	// One DataSource scoped to this doctype. Switching tabs only changes
	// columns (v1) — the data source and current page are preserved.
	const baseDatasource = $derived(
		driver.domain(doctype.domain).doctype<Record<string, unknown>>(doctype.doctype) as DataSource<
			Record<string, unknown>
		>
	);

	/** Bumped after a row restore so the trash table refetches (the Table
	 * reloads whenever its `datasource` input changes identity). */
	let restoreSeq = $state(0);

	// All modes re-wrap the base DataSource in a fresh object. The `Table`
	// reloads when its `datasource` input changes identity, so a `refreshSignal`
	// bump (import job landed), a `restoreSeq` bump (row restored), a trash-mode
	// toggle, or a driver/doctype swap must produce a new wrapper object.
	// B-106: live mode returned the base directly, so the signal bump kept the
	// same reference and the listing never reloaded.
	// Tradeoff: the wrapper rebuilds on every tracked dependency change, as
	// trash mode already did — these are the only tracked dependencies, so
	// unrelated reactivity causes no refetch.
	const datasource = $derived.by<DataSource<Record<string, unknown>>>(() => {
		void restoreSeq;
		// The import-completion signal: a bump re-wraps the source so the Table's
		// reload effect re-runs and the listing shows the imported rows.
		void refreshSignal;
		const base = baseDatasource;
		if (includeDeleted) {
			return {
				list: (params) => base.list({ ...params, includeDeleted: true }),
				create: (content) => base.create(content),
				doc: (id) => base.doc(id)
			};
		}
		return {
			list: (params) => base.list(params),
			create: (content) => base.create(content),
			doc: (id) => base.doc(id)
		};
	});

	const qualifiedDoctype = $derived(`${doctype.domain}.${doctype.doctype}`);

	const rowKey = (item: Record<string, unknown>) => String(item.id ?? '');

	// ── Bulk selection ───────────────────────────────────────────────────
	//
	// One checkbox selection feeds the shared bulk bar on both surfaces. The
	// bar offers Delete plus every doctype action the caller may run with a
	// single argument bag; the writes run as a sequential frontend queue, one
	// document mutation per row (the store's one-mutation-one-transaction
	// contract). No batch endpoint exists, by design.
	let selected = $state<Set<string>>(new Set());
	/** True while a bulk run is in flight — the bar is disabled meanwhile. */
	let bulkRunning = $state(false);
	/** The action whose args the prompt collects; `null` while the prompt is closed. */
	let bulkAction = $state<ActionDef | null>(null);
	let bulkArgsOpen = $state(false);

	/** The bootstrap domains (`core`, `iam`, `app`) — the backend refuses to
	 *  drop them, so no bulk write is offered on their listings. */
	const systemDomain = $derived(isSystemDomain(doctype.domain));

	/** Trash mode never offers a selection: tombstones are already deleted,
	 *  and Restore keeps its own per-row surface. */
	const selectable = $derived(!includeDeleted && !systemDomain);

	/** Delete needs the grant; the system-domain and trash gates are already
	 *  folded into `selectable`. */
	const canBulkDelete = $derived(selectable && can(qualifiedDoctype, 'delete'));

	/**
	 * The doctype actions the bar offers in bulk: the caller holds the grant,
	 * every required argument has a renderer the args prompt can collect (the
	 * prompt collects ONE bag that is sent to every selected row), and the
	 * action carries no state gate (a mixed selection has no single valid
	 * state). An action whose required arg has no renderer is left out — the
	 * prompt could not collect it.
	 */
	const bulkActions = $derived.by<ActionDef[]>(() => {
		if (!selectable) return [];
		return doctype.actions.filter(
			(act) =>
				can(qualifiedDoctype, act.key) &&
				act.args.every((arg) => !arg.required || argControl(arg) !== null) &&
				act.states === undefined
		);
	});

	function toggleSelected(id: string) {
		const next = new Set(selected);
		if (next.has(id)) next.delete(id);
		else next.add(id);
		selected = next;
	}

	/** The header checkbox toggles the visible rows. `visibleIds` is the
	 *  current page (table) or the loaded buffer (grid). */
	function toggleSelectAll(visibleIds: string[]) {
		const allSelected = visibleIds.length > 0 && visibleIds.every((id) => selected.has(id));
		const next = new Set(selected);
		for (const id of visibleIds) {
			if (allSelected) next.delete(id);
			else next.add(id);
		}
		selected = next;
	}

	/** Table header checkbox — the surface hands the page's row keys. */
	function toggleSelectAllTable(visibleIds: string[]) {
		toggleSelectAll(visibleIds);
	}

	/** Grid header checkbox — the surface hands the loaded buffer's row keys. */
	function toggleSelectAllGrid(visibleIds: string[]) {
		toggleSelectAll(visibleIds);
	}

	/** A page, sort, filter, or tab change drops the selection: a hidden
	 *  selection must never ride into a destructive write. */
	function clearSelection() {
		if (selected.size > 0) selected = new Set();
	}

	/**
	 * Run one document write per selected row, sequentially. Sequential — not
	 * `Promise.all` — because parallel writes on overlapping aggregates risk
	 * backend deadlocks and a request burst. A per-row failure (a scoped 403,
	 * a guard 422) is an expected outcome, not a bug: the row stays selected
	 * and the caller reports the split.
	 */
	async function runBulk(
		ids: string[],
		run: (ref: DocumentRef<Record<string, unknown>>) => Promise<unknown>
	): Promise<{ ok: string[]; failed: { id: string; error: unknown }[] }> {
		const ds = driver.domain(doctype.domain).doctype<Record<string, unknown>>(doctype.doctype);
		const ok: string[] = [];
		const failed: { id: string; error: unknown }[] = [];
		for (const id of ids) {
			try {
				await run(ds.doc(id));
				ok.push(id);
			} catch (error) {
				failed.push({ id, error });
			}
		}
		return { ok, failed };
	}

	/** Shared tail of a bulk run: drop the succeeded ids, refetch, report. */
	function finishBulk(result: { ok: string[]; failed: { id: string; error: unknown }[] }) {
		const next = new Set(selected);
		for (const id of result.ok) next.delete(id);
		selected = next;
		restoreSeq += 1;
		if (result.failed.length === 0) {
			toast({ message: m.list_bulk_done({ count: result.ok.length }), variant: 'ok' });
			return;
		}
		const first = result.failed[0]?.error;
		toast({
			message: m.list_bulk_partial({
				ok: result.ok.length,
				failed: result.failed.length,
				error: first ? errorMessage(first) : ''
			}),
			variant: 'error'
		});
	}

	async function bulkDelete() {
		if (bulkRunning || selected.size === 0) return;
		const ids = [...selected];
		const ok = await confirm({
			variant: 'danger',
			title: m.list_bulk_delete_title({ count: ids.length }),
			message: m.list_bulk_delete_body({ count: ids.length }),
			confirmLabel: m.common_delete()
		});
		if (!ok) return;
		bulkRunning = true;
		try {
			finishBulk(await runBulk(ids, (ref) => ref.delete()));
		} finally {
			bulkRunning = false;
		}
	}

	async function runBulkAction(act: ActionDef, args: Record<string, unknown>) {
		const ids = [...selected];
		bulkRunning = true;
		try {
			finishBulk(await runBulk(ids, (ref) => ref.action(act.key, args)));
		} finally {
			bulkRunning = false;
		}
	}

	/** A bar action click: collect the args bag first when the action takes
	 *  any, else run at once. */
	function onBulkActionClick(act: ActionDef) {
		if (act.args.length > 0) {
			bulkAction = act;
			bulkArgsOpen = true;
			return;
		}
		void runBulkAction(act, {});
	}

	async function submitBulkArgs(args: Record<string, unknown>): Promise<boolean> {
		const act = bulkAction;
		if (!act) return false;
		await runBulkAction(act, args);
		bulkArgsOpen = false;
		bulkAction = null;
		return true;
	}

	/**
	 * The shared bulk bar, rendered into both surfaces' toolbar slot. It
	 * replaces the host toolbar while the selection is non-empty, so the
	 * export affordance never competes with a destructive action for space.
	 */

	function activeSlug(): string {
		const item = views[active];
		if (!item) return '';
		return viewSlugs(item)[0] ?? '';
	}

	/**
	 * Write the current active tab into `?view=<slug>` without pushing history
	 * (mirrors the `?field=` precedent). Shared by the click handler and the
	 * post-save focus path so the deep-link always matches the active tab.
	 */
	function syncUrlToActive(): void {
		setSearchParams({ view: activeSlug() });
	}

	function selectView(index: number) {
		active = index;
		// A new tab shows a different listing — a selection from the previous
		// one must not survive into it.
		clearSelection();
		syncUrlToActive();
	}

	/** Surface of a tab, for the lead icon. Defaults to `table`. */
	function tabSurface(index: number): CollectionSurface {
		const surface = views[index]?.data.surface;
		return surface === 'calendar' || surface === 'kanban' || surface === 'grid' ? surface : 'table';
	}

	// ── Grid surface state ────────────────────────────────────────────
	// The grid seeds its toolbar filter map at mount (the `{#key activeItem?.id}`
	// wrapper below remounts the surface per view), so the host hands it the
	// view's base filter, the persisted toolbar map, and the page's URL
	// filters — merged in that order. Toolbar edits persist back under the
	// same per-view record the table keeps (the grid stores no sort: its
	// sort is session-only by design). Sort is host-owned: the view's
	// `config.grid.sort` seeds the session sort (the surface default
	// `-updated_at` when absent), and a header click overrides it per view
	// for the session — the same split the table keeps between a view's
	// authored columns and its stored sort.

	/** Columns for the grid — the resolved listing columns plus the
	 *  grid-only `summary` and `editable: false` flags from the view config.
	 *  The grid re-derives writability from the doctype schema; only the
	 *  authored opt-out rides the column. */
	const gridColumns: GridColumn[] = $derived(
		columns.map((c) => {
			const cfg = activeView?.config?.columns?.find((col) => col.key === c.key);
			return {
				key: c.key,
				label: c.label,
				width: c.width,
				sortable: c.sortable,
				...(cfg?.editable === false ? { editable: false as const } : {})
			};
		})
	);

	/**
	 * The grid surface's seed filter map: the view's base filter, then the
	 * persisted toolbar map, then the page's URL filters (a shared deep link
	 * is explicit intent). The `{#key}` wrapper remounts the surface per
	 * view, so the seed lands once per activation.
	 *
	 * A stored filter whose field the doctype no longer carries (a
	 * republished doctype dropped it) is dropped by `dropUnknownFilter` —
	 * the backend answers `422` for an unknown filter key, which would
	 * brick the surface.
	 */
	const gridFilters = $derived.by(() => {
		const base = dropUnknownFilter(activeView?.config?.grid?.filters ?? {}, doctype.fields);
		const id = activeItem?.id;
		const stored =
			id !== undefined
				? loadViewState(viewStateStorageKey(parentDocId, id, 'live'))?.filters
				: undefined;
		return { ...base, ...stored, ...filters };
	});

	/**
	 * Write the grid toolbar's filter map back to localStorage — the same
	 * per-view record the table surface keeps. The map is stored whole (the
	 * base-filter keys it carries are the values the toolbar showed), so a
	 * toolbar edit on a base key persists too. The merge keeps the record's
	 * other members (the grid's saved column widths) intact.
	 */
	function handleGridFilterChange(next: Record<string, unknown>) {
		const id = activeItem?.id;
		if (id === undefined) return;
		clearSelection();
		updateViewState(viewStateStorageKey(parentDocId, id, 'live'), { sort: null, filters: next });
	}

	/**
	 * The grid's frozen-column count, clamped to the columns actually shown.
	 * A stored `frozen` wider than the live columns (a republished doctype
	 * dropped some) would pin columns that no longer exist — clamp it.
	 */
	const gridFrozen = $derived.by(() => {
		const frozen = activeView?.config?.grid?.frozen ?? 0;
		return Math.max(0, Math.min(frozen, gridColumns.length));
	});

	/** Per-view runtime sort overrides — view id → the last header click.
	 *  A tab-less listing has no saved view; it keys under `'default'`, the
	 *  same sentinel `viewStateStorageKey` mints for the tab-less listings. */
	let gridSorts = $state(new Map<string, SortState>());

	// Seed the tab-less sort override from localStorage once per listing, so a
	// header click survives a reload (the same per-view record the table and
	// the grid column widths persist under). A saved view keeps its own sort in
	// the view config and its override stays in memory for the session. A
	// `persistKey` of `null` disables persistence, as it does for the table.
	let sortSeeded = false;
	$effect(() => {
		if (sortSeeded || !plainGrid) return;
		sortSeeded = true;
		const key = viewStateKey;
		if (key === null) return;
		const stored = loadViewState(key)?.sort;
		if (!stored) return;
		const next = new Map(gridSorts);
		next.set('default', stored);
		gridSorts = next;
	});

	const gridSort = $derived.by<SortState>(() => {
		const override = gridSorts.get(activeItem?.id ?? 'default');
		if (override) return override;
		// Tab-less mode has no saved view to carry a sort — the host's
		// `plainGridSort` is the seed.
		const seed = plainGrid ? plainGridSort : (activeView?.config?.grid?.sort ?? []);
		const first = seed.find((entry) => {
			const key = entry.startsWith('-') ? entry.slice(1) : entry;
			return isSortableColumnKey(key);
		});
		if (!first) return { key: 'updated_at', desc: true };
		return { key: first.startsWith('-') ? first.slice(1) : first, desc: first.startsWith('-') };
	});

	function handleGridSort(key: string) {
		// Tab-less mode has no saved view to persist against — its override keys
		// under `'default'` and is written to localStorage, so it survives a
		// reload (the same record the table keeps its sort in).
		const id = activeItem?.id ?? 'default';
		// A re-sorted buffer shows a different set of rows first — drop the
		// selection rather than carry a hidden one into a bulk write.
		clearSelection();
		const current = gridSorts.get(id) ?? gridSort;
		const next: SortState =
			current.key === key ? { key, desc: !current.desc } : { key, desc: false };
		const nextMap = new Map(gridSorts);
		nextMap.set(id, next);
		gridSorts = nextMap;
		// Persist only the tab-less listing's override; a saved view keeps its
		// authored sort in the view config. `updateViewState` merges, so the
		// grid's column widths and the table's filter map stay intact.
		if (plainGrid && viewStateKey !== null) updateViewState(viewStateKey, { sort: next });
	}

	// ── Editor dialog state ────────────────────────────────────────────
	let editorOpen = $state(false);
	let editingView = $state<CollectionView | null>(null);
	let editingViewId = $state<string | null>(null);
	/** Surface preselected for a create opened from the starter. */
	let editorSurface = $state<CollectionSurface | null>(null);

	function openCreate(surface?: CollectionSurface) {
		editingView = null;
		editingViewId = null;
		editorSurface = surface ?? null;
		editorOpen = true;
	}

	function openEdit() {
		// Only a real (saved) view can be edited.
		if (!activeItem) return;
		editingView = activeItem.data;
		editingViewId = activeItem.id;
		editorSurface = null;
		editorOpen = true;
	}

	function handleSaved(view: CollectionView) {
		editorOpen = false;
		editingView = null;
		editingViewId = null;
		editorSurface = null;
		// The cached children list is now stale — drop it so the refetch below
		// actually hits the backend.
		collectionViewsCache.invalidate(parentDocId);
		// Refetch views, then focus the saved/created view by its name.
		focusName = view.name;
		refreshKey++;
	}

	// ── Header drag-reorder ───────────────────────────────────────────
	// The table reports a header drop as an index move; this handler applies
	// it to the active saved view's `config.columns` and PATCHes the view.
	// Only a real (saved) view reorders, and only when the viewer holds
	// `update` on `core.CollectionView` (a UI hint; the backend re-checks
	// the write).

	const columnsReorderable = $derived(
		!includeDeleted && activeItem !== null && can('core.CollectionView', 'update')
	);

	let reordering = $state(false);

	async function handleColumnMove(move: ColumnMoveEvent) {
		const item = activeItem;
		if (!item || reordering) return;
		const cfg = item.data.config?.columns;
		if (!cfg || cfg.length < 2) return;
		const { from, to } = move;
		if (from < 0 || to < 0 || from >= cfg.length || to >= cfg.length || from === to) return;
		const next = [...cfg];
		const [moved] = next.splice(from, 1);
		next.splice(to, 0, moved);
		reordering = true;
		try {
			await driver
				.domain('core')
				.doctype('DocType')
				.doc(parentDocId)
				.children<CollectionView>('collection_view')
				.doc(item.id)
				.update({ config: { columns: next } });
			// Same refresh path as the editor's save: drop the cached children
			// list, refetch, keep the active tab (the view's own name).
			collectionViewsCache.invalidate(parentDocId);
			focusName = item.data.name;
			refreshKey++;
		} catch (err) {
			toast({ message: errorMessage(err, m.common_save_failed()), variant: 'error' });
		} finally {
			reordering = false;
		}
	}

	/** True while a confirmed delete is in flight — blocks a second delete. */
	let deleting = $state(false);

	/**
	 * Delete the active saved view. The shared confirm dialog gates the
	 * write. The delete rides the same child route the views fetch reads;
	 * it is a soft delete, so the audit log can restore the view. After it
	 * lands, mirror `handleSaved`: drop the cached children list and bump
	 * the refresh key, so the views effect refetches. With zero views left,
	 * the starter screen takes over on its own.
	 */
	async function handleDelete() {
		// Only a real (saved) view can be deleted.
		if (!activeItem || deleting) return;
		const ok = await confirm({
			title: m.list_view_delete_confirm_title({ name: activeItem.data.name }),
			message: m.list_view_delete_confirm_body(),
			confirmLabel: m.common_delete(),
			variant: 'danger'
		});
		if (!ok) return;
		deleting = true;
		try {
			await driver
				.domain('core')
				.doctype('DocType')
				.doc(parentDocId)
				.children<CollectionView>('collection_view')
				.doc(activeItem.id)
				.delete();
			// The cached children list is now stale — drop it, then bump the
			// refresh key so the views effect refetches (same flow as a save).
			collectionViewsCache.invalidate(parentDocId);
			resyncUrl = true;
			refreshKey++;
		} catch (err) {
			// The delete failed (RBAC, network). The strip keeps the view; this
			// primitive has no error surface, so log for diagnosis only.
			console.error('list view delete failed', err);
		} finally {
			deleting = false;
		}
	}
</script>

<QuickViewHost {driver} rootDef={doctype} rootParentDocId={parentDocId} {detailHref}>
	{#snippet trigger(api)}
		<div
			class="listview"
			class:kanban-fill={activeView?.surface === 'kanban' && activeView.config?.kanban}
			class:grid-fill={(activeView?.surface === 'grid' || plainGrid) && !includeDeleted}
			class:table-fill={tableFill}
		>
			{#if showTabs && views.length > 0}
				<Tabs {tabs} bind:active onchange={selectView}>
					{#snippet icon(i: number)}
						<span class="surface-icon" aria-hidden="true">
							{#if tabSurface(i) === 'calendar'}
								<svg
									viewBox="0 0 24 24"
									width="14"
									height="14"
									fill="none"
									stroke="currentColor"
									stroke-width="2"
								>
									<rect x="3" y="4" width="18" height="18" rx="2" />
									<path d="M16 2v4M8 2v4M3 10h18" />
								</svg>
							{:else if tabSurface(i) === 'kanban'}
								<svg
									viewBox="0 0 24 24"
									width="14"
									height="14"
									fill="none"
									stroke="currentColor"
									stroke-width="2"
								>
									<rect x="3" y="4" width="6" height="16" rx="1" />
									<rect x="10" y="4" width="6" height="11" rx="1" />
									<rect x="17" y="4" width="4" height="8" rx="1" />
								</svg>
							{:else if tabSurface(i) === 'grid'}
								<svg
									viewBox="0 0 24 24"
									width="14"
									height="14"
									fill="none"
									stroke="currentColor"
									stroke-width="2"
								>
									<rect x="3" y="4" width="8" height="8" rx="1" />
									<rect x="13" y="4" width="8" height="8" rx="1" />
									<rect x="3" y="14" width="8" height="6" rx="1" />
									<rect x="13" y="14" width="8" height="6" rx="1" />
								</svg>
							{:else}
								<svg
									viewBox="0 0 24 24"
									width="14"
									height="14"
									fill="none"
									stroke="currentColor"
									stroke-width="2"
								>
									<path d="M3 6h18M3 12h18M3 18h18" />
								</svg>
							{/if}
						</span>
					{/snippet}
					{#snippet trailing()}
						<Can doctype="core.CollectionView" action="create">
							<button
								class="tab-add"
								aria-label={m.list_view_create()}
								title={m.list_view_create()}
								onclick={() => openCreate()}
							>
								<svg
									viewBox="0 0 24 24"
									width="15"
									height="15"
									fill="none"
									stroke="currentColor"
									stroke-width="2"
								>
									<path d="M12 5v14M5 12h14" />
								</svg>
							</button>
						</Can>
						{#if activeItem}
							<IconButton
								label={isPinned(activeItem.id) ? m.list_view_unpin() : m.list_view_pin()}
								aria-pressed={isPinned(activeItem.id)}
								class={isPinned(activeItem.id) ? 'tab-pinned' : ''}
								onclick={() => togglePin(activeItem.id)}
							>
								<svg
									viewBox="0 0 24 24"
									width="15"
									height="15"
									fill={isPinned(activeItem.id) ? 'currentColor' : 'none'}
									stroke="currentColor"
									stroke-width="2"
								>
									<path d="M12 17v5" />
									<path
										d="M9 10.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V6a1 1 0 0 0 0-2 1 1 0 0 0-1-1h-4a1 1 0 0 0-1 1 1 1 0 0 0 0 2Z"
									/>
								</svg>
							</IconButton>
							{#if activeView}
								<Can doctype="core.CollectionView" action="update">
									<IconButton label={m.list_view_edit()} onclick={() => openEdit()}>
										<svg
											viewBox="0 0 24 24"
											width="15"
											height="15"
											fill="none"
											stroke="currentColor"
											stroke-width="2"
										>
											<path d="M12 20h9" />
											<path d="M16.5 3.5a2.12 2.12 0 0 1 3 3L7 19l-4 1 1-4Z" />
										</svg>
									</IconButton>
								</Can>
							{/if}
							<Can doctype="core.CollectionView" action="delete">
								<IconButton
									label={m.list_view_delete()}
									disabled={deleting}
									onclick={() => handleDelete()}
								>
									<svg
										viewBox="0 0 24 24"
										width="15"
										height="15"
										fill="none"
										stroke="currentColor"
										stroke-width="2"
									>
										<path d="M3 6h18" />
										<path d="M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2" />
										<path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6" />
										<path d="M10 11v6M14 11v6" />
									</svg>
								</IconButton>
							</Can>
						{/if}
					{/snippet}
				</Tabs>
			{/if}

			{#if loading}
				<div class="listview-loading">{m.list_views_loading()}</div>
			{:else if showTabs && views.length === 0}
				<!-- Zero saved views (live or trash mode): the starter screen.
					 Trash mode with zero views also lands here — a listing
					 needs a view first; create one to browse tombstones. -->
				<CollectionViewStarter oncreate={(surface) => openCreate(surface)} />
			{:else if activeView?.surface === 'calendar' && activeView.config?.calendar}
				<Calendar
					{driver}
					{doctype}
					config={activeView.config.calendar}
					{refreshSignal}
					onChipClick={(id) => {
						if (typeof id === 'string' && id.length > 0) api.openRootDoc(id);
					}}
				/>
			{:else if activeView?.surface === 'kanban' && activeView.config?.kanban}
				<Kanban
					{driver}
					{doctype}
					config={activeView.config.kanban}
					{refreshSignal}
					onCardClick={(id) => api.openRootDoc(id)}
					onreferenceclick={api.openReference}
				/>
			{:else if (activeView?.surface === 'grid' || plainGrid) && !includeDeleted}
				<!-- Trash mode never renders the grid (tombstone rows cannot
					 edit) — it falls back to the table, like the other
					 surfaces' write affordances. The `{#key}` remounts the
					 surface per view so its mount-seeded toolbar filter map
					 never leaks across tabs. -->
				{#key activeItem?.id}
					<Grid
						columns={gridColumns}
						{datasource}
						{doctype}
						{driver}
						filters={gridFilters}
						onFilterChange={handleGridFilterChange}
						sort={gridSort}
						onSort={handleGridSort}
						frozen={gridFrozen}
						{rowKey}
						{pageSize}
						allowCreate={activeView?.config?.grid?.allow_create === true}
						{toolbarActions}
						{selectable}
						{selected}
						onSelect={toggleSelected}
						onSelectAll={toggleSelectAllGrid}
						{selectedActions}
						persistKey={viewStateKey}
						onRowClick={(row) => {
							const id = (row as Record<string, unknown>).id;
							if (typeof id === 'string' && id.length > 0) api.openRootDoc(id);
						}}
						onReferenceClick={api.openReference}
					/>
				{/key}
			{:else}
				<Table
					{datasource}
					{columns}
					{rowKey}
					{pageSize}
					{doctype}
					{driver}
					{filters}
					persistKey={viewStateKey}
					{toolbarActions}
					{selectable}
					{selected}
					onSelect={toggleSelected}
					onSelectAll={toggleSelectAllTable}
					{selectedActions}
					onPageChange={clearSelection}
					{columnsReorderable}
					onColumnMove={handleColumnMove}
					onRowClick={includeDeleted
						? undefined
						: (row) => {
								const id = row.id;
								if (typeof id === 'string' && id.length > 0) api.openRootDoc(id);
							}}
					onReferenceClick={api.openReference}
				/>
			{/if}
		</div>
	{/snippet}
</QuickViewHost>

<!-- The shared bulk bar, rendered into both surfaces' toolbar slot when the
	 checkbox selection is non-empty. Delete first (the reported need), then
	 one button per bulk-safe doctype action. Hidden in trash mode and on the
	 bootstrap domains (see `selectable`). -->
{#snippet selectedActions({ selected }: SelectedActionsArgs<Record<string, unknown>>)}
	<div class="bulk-bar" role="group" aria-label={m.list_bulk_bar_aria()}>
		<span class="bulk-count">{m.table_selected_count({ count: selected.size })}</span>
		{#if canBulkDelete}
			<Button variant="danger" size="sm" disabled={bulkRunning} onclick={() => void bulkDelete()}>
				{m.common_delete()}
			</Button>
		{/if}
		{#each bulkActions as act (act.key)}
			<Button size="sm" disabled={bulkRunning} onclick={() => onBulkActionClick(act)}>
				{act.label ?? humanize(act.key)}
			</Button>
		{/each}
		<Button variant="ghost" size="sm" disabled={bulkRunning} onclick={clearSelection}>
			{m.list_bulk_clear()}
		</Button>
	</div>
{/snippet}

<!-- Args prompt for a bulk action that takes arguments — one bag for every
	 selected row. Portalled to <body>; the bar sets the action and opens it. -->
<ActionArgsDialog
	bind:open={bulkArgsOpen}
	action={bulkAction}
	{driver}
	domain={doctype.domain}
	onsubmit={submitBulkArgs}
/>

<!-- Trailing cell renderer for the trash-mode Restore action column.
	 Referenced from the `columns` derivation in the script. -->
{#snippet restoreCell(item: Record<string, unknown>, _col: Column<Record<string, unknown>>)}
	{@const id = item.id}
	{#if typeof id === 'string' && id.length > 0}
		<RestoreButton
			doctype={qualifiedDoctype}
			doc={datasource.doc(id)}
			onRestored={() => {
				restoreSeq += 1;
			}}
		/>
	{/if}
{/snippet}

{#if editorOpen}
	<CollectionViewEditor
		{driver}
		{doctype}
		{parentDocId}
		view={editingView}
		viewId={editingViewId ?? undefined}
		initialSurface={editorSurface ?? undefined}
		{viewerId}
		onclose={() => {
			editorOpen = false;
			editingView = null;
			editingViewId = null;
			editorSurface = null;
		}}
		onsaved={handleSaved}
	/>
{/if}

<style>
	/* ── List view — tab row renders through the shared Tabs component ── */
	.listview {
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		overflow: hidden;
	}

	/* Kanban, grid, and table surfaces — the fill chain. The host becomes a
	   flex column and takes the full height. The board fills the page, and
	   each lane fits the board. The grid and table frames take the rest, and
	   their rows scroll inside. Calendar keeps its content height. */
	.listview.kanban-fill,
	.listview.grid-fill,
	.listview.table-fill {
		display: flex;
		flex-direction: column;
		height: 100%;
	}

	/* Lead icon rendered through the Tabs `icon` snippet. The tab-on class
	   lives on the tab button rendered inside Tabs, so scope through :global. */
	.surface-icon {
		display: inline-flex;
		align-items: center;
		justify-content: center;
		color: var(--text-3);
		flex: none;
		transition: color 0.12s;
	}

	:global(.tab-on) .surface-icon {
		color: var(--accent-ink);
	}

	.tab-add {
		width: 34px;
		height: 34px;
		align-self: center;
		display: inline-flex;
		align-items: center;
		justify-content: center;
		color: var(--text-3);
		border: none;
		background: none;
		border-radius: var(--r);
		cursor: pointer;
		flex-shrink: 0;
		transition:
			background 0.12s,
			color 0.12s;
	}

	.tab-add:hover {
		background: var(--sunken);
		color: var(--accent-ink);
	}

	.tab-add:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	:global(.tab-pinned) {
		color: var(--accent-ink);
	}

	:global(.tab-pinned svg) {
		transform: rotate(45deg);
	}

	.listview-loading {
		padding: 32px 14px;
		text-align: center;
		color: var(--text-3);
		font-size: 13px;
	}

	/* The bulk bar rendered into either surface's toolbar slot. It replaces the
	   host toolbar while the selection is non-empty, so it shares the toolbar
	   row's height and alignment. */
	.bulk-bar {
		display: flex;
		align-items: center;
		gap: 8px;
		flex-wrap: wrap;
	}

	.bulk-count {
		color: var(--text-2);
		font-size: 13px;
		font-weight: 500;
		white-space: nowrap;
	}
</style>
