<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import ErrorBoundary from '$lib/components/primitives/surfaces/ErrorBoundary.svelte';
	import { Bot, X, Minus, Maximize2, Minimize2, PanelRight, PanelRightClose } from '@lucide/svelte';
	import type { Snippet } from 'svelte';
	import {
		readAssistantCollapsed,
		writeAssistantCollapsed,
		readAssistantMaximized,
		writeAssistantMaximized,
		readAssistantWidth,
		writeAssistantWidth,
		readAssistantHeight,
		writeAssistantHeight,
		readAssistantWinX,
		writeAssistantWinX,
		readAssistantWinY,
		writeAssistantWinY,
		readAssistantBarX,
		writeAssistantBarX,
		readAssistantBarY,
		writeAssistantBarY,
		readAssistantBarWidth,
		writeAssistantBarWidth,
		BAR_WIDTH_MIN,
		DOCK_WIDTH_MIN,
		WIN_WIDTH_MIN,
		WIN_HEIGHT_MIN
	} from './assistantWindowState.js';

	/**
	 * Floating assistant window — the shared shell for every assistant mount.
	 *
	 * Window chrome only: a draggable header with the title, an optional
	 * scope badge and the Maximize / Collapse / Close actions, edge/corner
	 * resize, and the persisted window state (collapsed, maximized, size).
	 * The body comes in through the `children` snippet — normally a
	 * `ChatPanel` mount, so each surface keeps its own conversation factory,
	 * page context and renderers while the window looks and behaves the
	 * same everywhere.
	 *
	 * Per the configure UX brief addendum: the assistant is a floating,
	 * collapsible window; open/collapse state persists in local session
	 * storage. The expanded window position persists in localStorage
	 * (clamped into the live viewport on restore, so a monitor change can
	 * never strand it off-screen); the collapsed bar persists its position
	 * and width, so it reopens where the user left it. The window is
	 * `position: fixed` with a bottom-right default inset.
	 */

	let {
		/** Header title — the configured assistant name on both mounts. */
		title = m.assistant_title(),
		/** Scope badge in the header, e.g. the builder draft domain. Omitted
		 * on surfaces with no scope to show. */
		badge = undefined,
		/** Called when the user clicks the close (X) button. */
		onclose = undefined,
		/** Render as a docked, full-height column instead of a floating window.
		 * Docked mode drops the fixed positioning, drag, collapse and edge
		 * resize; the host lays it out in its own grid. */
		docked = false,
		/** Called when the user toggles dock/undock. Only rendered when set. */
		ondocktoggle = undefined,
		/** Docked-column width (px), two-way bindable. When set, the docked
		 * window shows a right-edge drag handle that adjusts it; the host owns
		 * the persistence and the grid column size. */
		dockWidth = $bindable(undefined),
		/** The surface body — normally a `ChatPanel` mount. */
		children
	}: {
		title?: string;
		badge?: string;
		onclose?: () => void;
		docked?: boolean;
		ondocktoggle?: () => void;
		dockWidth?: number;
		children: Snippet;
	} = $props();

	// ── Window state ──────────────────────────────────────────────────────────
	//
	// `collapsed` shrinks the window to just its header. `maximized` expands
	// it to fill the page minus a gap, overriding the floating position/size
	// until restored. Both persist in sessionStorage.

	let collapsed = $state(readAssistantCollapsed());

	// Persist only when the value actually changed; without the guard the effect
	// would write to sessionStorage on every render that re-evaluates
	// `collapsed` (e.g. an unrelated prop change), which is wasted work and
	// noisy against the storage budget.
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastCollapsed = collapsed;
	$effect(() => {
		if (collapsed !== lastCollapsed) {
			lastCollapsed = collapsed;
			writeAssistantCollapsed(collapsed);
		}
	});

	function toggleCollapse() {
		collapsed = !collapsed;
	}

	/**
	 * Escape minimizes the window — but only when the focus sits inside it
	 * (the composer, the header controls), so the key never fights dialogs
	 * or other surfaces. `stopPropagation` keeps the global shortcut
	 * dispatcher out: minimizing consumes the Escape.
	 */
	function onWindowKeydown(e: KeyboardEvent) {
		if (e.key !== 'Escape') return;
		if (!collapsed) {
			collapsed = true;
			e.preventDefault();
		}
		e.stopPropagation();
	}

	let maximized = $state(readAssistantMaximized());

	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastMaximized = maximized;
	$effect(() => {
		if (maximized !== lastMaximized) {
			lastMaximized = maximized;
			writeAssistantMaximized(maximized);
		}
	});

	function toggleMaximize() {
		maximized = !maximized;
		// Maximize and restore always expand the full window — either button
		// click must never leave the collapsed title bar on screen.
		collapsed = false;
	}

	// Drag state. The collapsed bar keeps its own persisted position (-1 =
	// still unset — the bar then sits docked at the bottom edge, at the
	// window's x).
	const HEADER_HEIGHT = 40;
	// User-resizable window width/height (persisted). Clamped live so the
	// window always fits the viewport and stays above the usable minimum.
	let winWidth = $state(readAssistantWidth());
	let winHeight = $state(readAssistantHeight());

	/**
	 * Seeds the floating-window position from localStorage, clamped into the
	 * live viewport (against the seeded window size), so a position saved on
	 * a larger monitor can never strand the window off-screen. A missing
	 * axis keeps the -1 sentinel — `geometry` then falls back to the default
	 * bottom-right inset for that axis. The size comes from the same storage
	 * read that seeded `winWidth` — no reactive state runs at init.
	 */
	function seedWindowPos(): { x: number; y: number } {
		if (typeof window === 'undefined') return { x: -1, y: -1 };
		const storedX = readAssistantWinX();
		const storedY = readAssistantWinY();
		const width = Math.max(WIN_WIDTH_MIN, readAssistantWidth());
		return {
			x: storedX === null ? -1 : Math.max(0, Math.min(window.innerWidth - width, storedX)),
			y:
				storedY === null
					? -1
					: Math.max(HEADER_HEIGHT, Math.min(window.innerHeight - HEADER_HEIGHT, storedY))
		};
	}

	let pos = $state(seedWindowPos());
	let barPos = $state({
		x: readAssistantBarX() ?? -1,
		y: readAssistantBarY() ?? -1
	});
	let dragging = $state(false);
	let dragOffset = $state({ x: 0, y: 0 });

	// Default inset: bottom-right window.
	const DEFAULT_RIGHT = 24;
	const DEFAULT_BOTTOM = 24;
	// Live viewport caps so a saved size never overflows a smaller screen.
	const MAX_WIDTH = $derived(
		typeof window === 'undefined' ? WIN_WIDTH_MIN : Math.max(WIN_WIDTH_MIN, window.innerWidth)
	);
	const MAX_HEIGHT = $derived(
		typeof window === 'undefined' ? WIN_HEIGHT_MIN : Math.max(WIN_HEIGHT_MIN, window.innerHeight)
	);
	// Gap from the viewport edges when maximized.
	const MAXIMIZED_GAP = 16;

	// Collapsed-bar width. `null` = unset — the bar inherits the window
	// width until the user resizes it; then it persists its own value.
	let barWidth = $state<number | null>(readAssistantBarWidth());

	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastWinWidth = winWidth;
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastWinHeight = winHeight;
	$effect(() => {
		if (winWidth !== lastWinWidth) {
			lastWinWidth = winWidth;
			writeAssistantWidth(winWidth);
		}
	});
	$effect(() => {
		if (winHeight !== lastWinHeight) {
			lastWinHeight = winHeight;
			writeAssistantHeight(winHeight);
		}
	});

	// Collapsed-bar position persists. The writes guard on a changed value,
	// so the seeded sentinel never stores a computed default — the bar
	// position lands in storage only after the user moves the bar.
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastBarX = barPos.x;
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastBarY = barPos.y;
	$effect(() => {
		if (barPos.x !== lastBarX) {
			lastBarX = barPos.x;
			writeAssistantBarX(barPos.x);
		}
		if (barPos.y !== lastBarY) {
			lastBarY = barPos.y;
			writeAssistantBarY(barPos.y);
		}
	});

	// Collapsed-bar width persists. `null` = unset — the bar keeps
	// inheriting the window width until the user resizes it.
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastBarWidth: number | null = barWidth;
	$effect(() => {
		if (barWidth !== lastBarWidth) {
			lastBarWidth = barWidth;
			if (barWidth !== null) writeAssistantBarWidth(barWidth);
		}
	});

	// Expanded-window position persists. The writes guard on a changed value,
	// so the seeded sentinel (-1) never stores a computed default — the
	// position lands in storage only after the user moves or resizes the
	// window. A half-set position (one axis still -1 after a resize without
	// a prior drag) writes the real axis only.
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastPosX = pos.x;
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastPosY = pos.y;
	$effect(() => {
		if (pos.x !== lastPosX) {
			lastPosX = pos.x;
			if (pos.x >= 0) writeAssistantWinX(pos.x);
		}
		if (pos.y !== lastPosY) {
			lastPosY = pos.y;
			if (pos.y >= 0) writeAssistantWinY(pos.y);
		}
	});

	// Keep the window inside the viewport on resize so a saved size from a
	// larger monitor never overflows a smaller one, and the window never
	// gets lost off-screen if the browser shrinks.
	$effect(() => {
		const w = Math.max(WIN_WIDTH_MIN, Math.min(MAX_WIDTH, winWidth));
		const h = Math.max(WIN_HEIGHT_MIN, Math.min(MAX_HEIGHT, winHeight));
		if (w !== winWidth || h !== winHeight) {
			winWidth = w;
			winHeight = h;
		}
	});

	// Compute default position lazily — guard against SSR / undefined window.
	const initialPos = $derived.by(() => {
		if (typeof window === 'undefined') return { x: 0, y: 0 };
		return {
			x: window.innerWidth - winWidth - DEFAULT_RIGHT,
			y: window.innerHeight - winHeight - DEFAULT_BOTTOM
		};
	});

	// Current geometry. Collapsed wins over maximized — the minimized window
	// is the 40 px title bar. It starts docked at the bottom edge of the
	// viewport (same x and width as the floating window); a stored bar
	// position and width win instead and clamp on-screen. Letting the
	// maximized box win while the body is hidden would leave a full-size
	// empty surface. Otherwise maximized overrides the floating
	// position/size.
	const geometry = $derived.by(() => {
		if (typeof window === 'undefined') {
			return { x: 0, y: 0, width: winWidth, height: winHeight };
		}
		if (collapsed) {
			const width = Math.min(barWidth ?? winWidth, window.innerWidth);
			const x =
				barPos.x < 0
					? pos.x < 0
						? initialPos.x
						: pos.x
					: Math.max(0, Math.min(window.innerWidth - width, barPos.x));
			const y =
				barPos.y < 0
					? window.innerHeight - HEADER_HEIGHT - DEFAULT_BOTTOM
					: Math.max(0, Math.min(window.innerHeight - HEADER_HEIGHT, barPos.y));
			return { x, y, width, height: HEADER_HEIGHT };
		}
		if (maximized) {
			return {
				x: MAXIMIZED_GAP,
				y: MAXIMIZED_GAP,
				width: Math.max(0, window.innerWidth - MAXIMIZED_GAP * 2),
				height: Math.max(HEADER_HEIGHT, window.innerHeight - MAXIMIZED_GAP * 2)
			};
		}
		return {
			x: pos.x < 0 ? initialPos.x : pos.x,
			y: pos.y < 0 ? initialPos.y : pos.y,
			width: winWidth,
			height: winHeight
		};
	});

	function onDragStart(e: PointerEvent) {
		// The maximized window never drags — it is pinned to the viewport.
		// A collapsed bar stays draggable even then: collapsed wins in the
		// geometry, so the bar is the rendered surface, not the pinned box.
		if (maximized && !collapsed) return;
		// Only the header drag handle starts a drag; ignore clicks on the
		// buttons inside the header (they have their own onclick handlers).
		const target = e.target as HTMLElement;
		if (target.closest('button')) return;
		dragging = true;
		(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		// Offset = pointer minus the dragged surface's current top-left: the
		// floating window while expanded, the bar while collapsed.
		dragOffset = { x: e.clientX - geometry.x, y: e.clientY - geometry.y };
	}

	function onDragMove(e: PointerEvent) {
		if (!dragging) return;
		const nx = e.clientX - dragOffset.x;
		const ny = e.clientY - dragOffset.y;
		// Clamp to keep the dragged surface within the viewport.
		const win = typeof window !== 'undefined' ? window : null;
		if (!win) return;
		if (collapsed) {
			// The bar moves as a whole strip: any position on screen, same
			// 40 px height. It is no longer pinned to the bottom edge.
			const width = Math.min(barWidth ?? winWidth, win.innerWidth);
			barPos = {
				x: Math.max(0, Math.min(win.innerWidth - width, nx)),
				y: Math.max(0, Math.min(win.innerHeight - HEADER_HEIGHT, ny))
			};
			return;
		}
		const clampedX = Math.max(0, Math.min(win.innerWidth - winWidth, nx));
		const clampedY = Math.max(HEADER_HEIGHT, Math.min(win.innerHeight - HEADER_HEIGHT, ny));
		pos = { x: clampedX, y: clampedY };
	}

	function onDragEnd(e: PointerEvent) {
		if (!dragging) return;
		dragging = false;
		(e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
	}

	// ── Edge / corner resize (all four edges and four corners) ─────────────
	//
	// The floating window is freely resizable from every edge and corner. Each
	// drag moves only the grabbed edge(s); the opposite edge stays anchored, so
	// the window grows or shrinks from the side the user pulls. The rendered
	// geometry always stays inside the viewport and above the minimum size.
	// Disabled while maximized (pinned); while collapsed the bar resizes through
	// its own width handle below. Each handle captures the pointer so the drag
	// survives even if the cursor leaves the handle element.
	type ResizeEdge =
		| 'left'
		| 'right'
		| 'top'
		| 'bottom'
		| 'top-left'
		| 'top-right'
		| 'bottom-left'
		| 'bottom-right';
	let resizeEdge = $state<ResizeEdge | null>(null);
	/** Window rect captured at resize start (viewport coords). */
	let resizeRect = $state({ left: 0, top: 0, right: 0, bottom: 0 });

	/** Clamps `v` into `[lo, hi]`. */
	function clamp(v: number, lo: number, hi: number): number {
		return Math.max(lo, Math.min(hi, v));
	}

	function onResizeStart(e: PointerEvent, edge: ResizeEdge) {
		if (maximized || collapsed) return;
		const winEl = (e.currentTarget as HTMLElement).closest(
			'.assistant-window'
		) as HTMLElement | null;
		if (!winEl) return;
		const rect = winEl.getBoundingClientRect();
		resizeRect = { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom };
		resizeEdge = edge;
		(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		e.stopPropagation();
	}

	function onResizeMove(e: PointerEvent) {
		if (!resizeEdge) return;
		const win = typeof window !== 'undefined' ? window : null;
		if (!win) return;
		let { left, top, right, bottom } = resizeRect;
		// Which edges follow the pointer; the others stay anchored.
		const movesLeft =
			resizeEdge === 'left' || resizeEdge === 'top-left' || resizeEdge === 'bottom-left';
		const movesRight =
			resizeEdge === 'right' || resizeEdge === 'top-right' || resizeEdge === 'bottom-right';
		const movesTop =
			resizeEdge === 'top' || resizeEdge === 'top-left' || resizeEdge === 'top-right';
		const movesBottom =
			resizeEdge === 'bottom' || resizeEdge === 'bottom-left' || resizeEdge === 'bottom-right';
		// Move each dragged edge to the pointer, clamped so the window keeps its
		// minimum size, never exceeds the viewport max, and stays on-screen.
		if (movesLeft) {
			left = clamp(e.clientX, Math.max(0, right - MAX_WIDTH), right - WIN_WIDTH_MIN);
		}
		if (movesRight) {
			right = clamp(e.clientX, left + WIN_WIDTH_MIN, Math.min(win.innerWidth, left + MAX_WIDTH));
		}
		if (movesTop) {
			top = clamp(e.clientY, Math.max(0, bottom - MAX_HEIGHT), bottom - WIN_HEIGHT_MIN);
		}
		if (movesBottom) {
			bottom = clamp(e.clientY, top + WIN_HEIGHT_MIN, Math.min(win.innerHeight, top + MAX_HEIGHT));
		}
		pos = { x: left, y: top };
		winWidth = right - left;
		winHeight = bottom - top;
	}

	function onResizeEnd(e: PointerEvent) {
		if (!resizeEdge) return;
		resizeEdge = null;
		(e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
	}

	// ── Collapsed-bar width resize ──────────────────────────────────────
	//
	// The bar resizes from its LEFT edge; the right edge stays put. The
	// handle renders only while collapsed — the expanded window uses the
	// edge/corner handles above. A resize persists the width and the bar
	// position, so the bar reopens at the size the user set.
	let barResizing = $state(false);
	/** Fixed right-edge anchor captured at bar resize start (viewport x). */
	let barResizeAnchor = $state(0);

	function onBarResizeStart(e: PointerEvent) {
		if (!collapsed) return;
		// Materialize an unset bar position first, so the anchor math below
		// works on real coordinates and the resize persists a full position.
		if (barPos.x < 0) barPos = { x: geometry.x, y: geometry.y };
		barResizeAnchor = barPos.x + (barWidth ?? winWidth);
		barResizing = true;
		(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		e.stopPropagation();
	}

	function onBarResizeMove(e: PointerEvent) {
		if (!barResizing) return;
		const win = typeof window !== 'undefined' ? window : null;
		if (!win) return;
		// Desired width = distance from the pointer to the fixed right edge.
		const desired = barResizeAnchor - e.clientX;
		// Clamp: never below the minimum, never past the viewport's left
		// edge, so the bar never inverts and its x stays on-screen.
		const nextWidth = Math.max(BAR_WIDTH_MIN, Math.min(desired, barResizeAnchor));
		barWidth = nextWidth;
		barPos = { ...barPos, x: barResizeAnchor - nextWidth };
	}

	function onBarResizeEnd(e: PointerEvent) {
		if (!barResizing) return;
		barResizing = false;
		(e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
	}

	// ── Docked width resize ────────────────────────────────────────────────
	//
	// The docked column resizes from its RIGHT edge; the left edge (against the
	// rail) stays put. The width lives in the two-way `dockWidth` prop, so the
	// host persists it and sizes the shell grid column. Hidden while floating —
	// the edge/corner handles own resizing then.
	let dockResizing = $state(false);
	let dockResizeLeft = 0;
	let dockLastX = 0;
	let dockRaf = 0;

	function applyDockWidth(clientX: number) {
		const win = typeof window !== 'undefined' ? window : null;
		if (!win) return;
		// Width = pointer x - the column's left edge, clamped to the viewport.
		const desired = clientX - dockResizeLeft;
		dockWidth = Math.max(DOCK_WIDTH_MIN, Math.min(desired, win.innerWidth - dockResizeLeft));
	}

	function onDockResizeStart(e: PointerEvent) {
		if (!docked) return;
		dockResizing = true;
		dockLastX = e.clientX;
		// The column's left edge cannot move mid-drag — capture it once.
		const el = (e.currentTarget as HTMLElement).parentElement;
		if (el) dockResizeLeft = el.getBoundingClientRect().left;
		(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		e.stopPropagation();
	}

	function onDockResizeMove(e: PointerEvent) {
		if (!dockResizing) return;
		dockLastX = e.clientX;
		// Coalesce: pointer events can fire far faster than frames render.
		if (dockRaf) return;
		dockRaf = requestAnimationFrame(() => {
			dockRaf = 0;
			applyDockWidth(dockLastX);
		});
	}

	function onDockResizeEnd(e: PointerEvent) {
		if (!dockResizing) return;
		dockResizing = false;
		// Apply the final pointer position synchronously — a pending frame would
		// otherwise drop the last move or land it after the release.
		if (dockRaf) {
			cancelAnimationFrame(dockRaf);
			dockRaf = 0;
		}
		applyDockWidth(dockLastX);
		(e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
	}

	// Keep the window inside the viewport on resize so it never gets lost
	// off-screen if the user resizes their browser smaller. (Maximized geometry
	// is recomputed reactively via `geometry` and needs no clamping here.)
	$effect(() => {
		const handler = () => {
			if (typeof window === 'undefined' || maximized) return;
			// A -1 axis is still unset (geometry falls back to the default for
			// that axis) — clamp only the axes that hold a real position.
			const clampedX =
				pos.x < 0 ? pos.x : Math.max(0, Math.min(window.innerWidth - winWidth, pos.x));
			const clampedY =
				pos.y < 0
					? pos.y
					: Math.max(HEADER_HEIGHT, Math.min(window.innerHeight - HEADER_HEIGHT, pos.y));
			if (clampedX !== pos.x || clampedY !== pos.y) pos = { x: clampedX, y: clampedY };
		};
		window.addEventListener('resize', handler);
		return () => window.removeEventListener('resize', handler);
	});
</script>

<div
	class="assistant-window"
	class:collapsed={collapsed && !docked}
	class:dragging={dragging && !docked}
	class:maximized={maximized && !docked}
	class:docked
	class:resize-dragging={!!resizeEdge || barResizing || dockResizing}
	style:left={docked ? undefined : `${geometry.x}px`}
	style:top={docked ? undefined : `${geometry.y}px`}
	style:width={docked ? undefined : `${geometry.width}px`}
	style:height={docked ? undefined : `${geometry.height}px`}
	role="dialog"
	aria-label={m.assistant_title()}
	tabindex="-1"
	onkeydown={onWindowKeydown}
>
	<div
		class="window-header"
		role="toolbar"
		tabindex="-1"
		aria-label={m.assistant_window_controls_aria()}
		onpointerdown={docked ? undefined : onDragStart}
		onpointermove={docked ? undefined : onDragMove}
		onpointerup={docked ? undefined : onDragEnd}
		onpointercancel={docked ? undefined : onDragEnd}
	>
		<span class="title">
			<Bot size={14} stroke-width={1.9} />
			<span>{title}</span>
		</span>
		{#if badge}
			<span class="badge" title={badge}>{badge}</span>
		{/if}
		<div class="header-actions">
			{#if ondocktoggle}
				<button
					class="icon-btn"
					type="button"
					onclick={ondocktoggle}
					aria-label={docked ? m.assistant_undock_aria() : m.assistant_dock_aria()}
					aria-pressed={docked}
					title={docked ? m.assistant_undock() : m.assistant_dock()}
				>
					{#if docked}
						<PanelRightClose size={14} stroke-width={1.9} />
					{:else}
						<PanelRight size={14} stroke-width={1.9} />
					{/if}
				</button>
			{/if}
			{#if !docked}
				<button
					class="icon-btn"
					type="button"
					onclick={toggleMaximize}
					aria-label={maximized ? m.assistant_restore_aria() : m.assistant_maximize_aria()}
					aria-pressed={maximized}
					title={maximized ? m.assistant_restore() : m.assistant_maximize()}
				>
					{#if maximized}
						<Minimize2 size={14} stroke-width={1.9} />
					{:else}
						<Maximize2 size={14} stroke-width={1.9} />
					{/if}
				</button>
				<button
					class="icon-btn"
					type="button"
					onclick={toggleCollapse}
					aria-label={collapsed ? m.assistant_expand_aria() : m.assistant_collapse_aria()}
					aria-pressed={!collapsed}
					title={collapsed ? m.assistant_expand() : m.assistant_collapse()}
				>
					<Minus size={14} stroke-width={1.9} />
				</button>
			{/if}
			{#if onclose}
				<button
					class="icon-btn"
					type="button"
					onclick={onclose}
					aria-label={m.assistant_close_aria()}
					title={m.common_close()}
				>
					<X size={14} stroke-width={1.9} />
				</button>
			{/if}
		</div>
	</div>

	<!-- Keep the body mounted while collapsed — CSS hides it (display:none).
	     An unmount here would drop the hosted panel's state: the selected
	     conversation, the loaded turns, the composer text, and a live stream. -->
	<!-- The window mounts at the root layout, outside the page-level boundary,
	     and renders model-generated content (preview cards, document cards) —
	     a crash here must degrade to the fallback card inside the window, not
	     take the whole app down through the app-level boundary. Closing and
	     reopening the window remounts a fresh boundary. -->
	<div class="window-body" class:body-hidden={collapsed && !docked}>
		<ErrorBoundary>{@render children?.()}</ErrorBoundary>
	</div>

	<!-- Edge / corner resize handles (all four edges and four corners). The
	     floating window is freely resizable from every side. Hidden while
	     maximized or collapsed so they never intercept the maximized window or
	     the bar — the bar has its own width handle below. -->
	{#if !docked && !maximized && !collapsed}
		<div
			class="resize-handle resize-left"
			role="separator"
			aria-orientation="vertical"
			aria-label={m.assistant_resize_width_aria()}
			onpointerdown={(e) => onResizeStart(e, 'left')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-right"
			role="separator"
			aria-orientation="vertical"
			aria-label={m.assistant_resize_width_aria()}
			onpointerdown={(e) => onResizeStart(e, 'right')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-top"
			role="separator"
			aria-orientation="horizontal"
			aria-label={m.assistant_resize_height_aria()}
			onpointerdown={(e) => onResizeStart(e, 'top')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-bottom"
			role="separator"
			aria-orientation="horizontal"
			aria-label={m.assistant_resize_height_aria()}
			onpointerdown={(e) => onResizeStart(e, 'bottom')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-tl"
			role="separator"
			aria-label={m.assistant_resize_aria()}
			onpointerdown={(e) => onResizeStart(e, 'top-left')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-tr"
			role="separator"
			aria-label={m.assistant_resize_aria()}
			onpointerdown={(e) => onResizeStart(e, 'top-right')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-bl"
			role="separator"
			aria-label={m.assistant_resize_aria()}
			onpointerdown={(e) => onResizeStart(e, 'bottom-left')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
		<div
			class="resize-handle resize-br"
			role="separator"
			aria-label={m.assistant_resize_aria()}
			onpointerdown={(e) => onResizeStart(e, 'bottom-right')}
			onpointermove={onResizeMove}
			onpointerup={onResizeEnd}
			onpointercancel={onResizeEnd}
		></div>
	{/if}

	<!-- Docked width handle. The docked column resizes from its RIGHT edge
	     (against the main content); the left edge stays put against the rail.
	     Shown only while docked and a width binding is present. -->
	{#if docked && dockWidth !== undefined}
		<div
			class="resize-handle resize-right"
			role="separator"
			aria-orientation="vertical"
			aria-label={m.assistant_resize_width_aria()}
			onpointerdown={onDockResizeStart}
			onpointermove={onDockResizeMove}
			onpointerup={onDockResizeEnd}
			onpointercancel={onDockResizeEnd}
		></div>
	{/if}

	<!-- Collapsed-bar width handle. The bar resizes from its left edge; the
	     right edge stays put. Hidden while expanded — the edge/corner handles
	     above own resizing then. -->
	{#if !docked && collapsed}
		<div
			class="resize-handle resize-left"
			role="separator"
			aria-orientation="vertical"
			aria-label={m.assistant_resize_width_aria()}
			onpointerdown={onBarResizeStart}
			onpointermove={onBarResizeMove}
			onpointerup={onBarResizeEnd}
			onpointercancel={onBarResizeEnd}
		></div>
	{/if}
</div>

<style>
	.assistant-window {
		position: fixed;
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border-strong, var(--border));
		border-radius: var(--r);
		box-shadow:
			0 10px 30px rgba(0, 0, 0, 0.18),
			0 2px 8px rgba(0, 0, 0, 0.08);
		overflow: hidden;
		/* The lowest floating tier: above the app chrome and every in-surface
		   sticky layer (the Grid header/frozen cells sit at 2–5), below the
		   QuickView peek drawer (10/11) and every in-surface popup (30/50), so a
		   peek drawer or a fullscreen expand opened over the window paints above
		   it. Below the first dialog tier (100) too, so a modal backdrop dims the
		   window. */
		z-index: 6;
		/* Animate geometry (maximize/restore, collapse) but disable during drag. */
		transition:
			left 0.18s ease,
			top 0.18s ease,
			width 0.18s ease,
			height 0.18s ease;
	}

	.assistant-window.dragging,
	.assistant-window.resize-dragging {
		transition: none;
	}

	/* Docked: the window fills its host grid cell as a full-height column. No
	   fixed positioning, no floating shadow, no rounded outer corners — it
	   reads as a panel of the shell, not a card over it. */
	.assistant-window.docked {
		position: static;
		width: 100%;
		height: 100%;
		border-radius: 0;
		border: none;
		border-right: 1px solid var(--border);
		box-shadow: none;
		transition: none;
		/* In-flow shell chrome, not an overlay: normal z-index (0) so it forms a
		   base stacking context and can never paint above the rail or its
		   floating menus. The sidebar column stacks at z 1 (see AppShell), so
		   every rail menu — the collapsed domain dropdown included — stays above
		   the docked column. */
		z-index: 0;
		isolation: auto;
	}

	.assistant-window.docked .window-header {
		cursor: default;
	}

	/* Prevent text selection while resizing the window edges/corner. */
	.assistant-window.resize-dragging {
		user-select: none;
	}

	.assistant-window.collapsed {
		border-radius: var(--r-sm) var(--r-sm) var(--r) var(--r);
	}

	/* Flex parent for the children snippet (the ChatPanel fills it with
	   flex:1). While collapsed it is display:none only — the children stay
	   mounted, so the hosted surface keeps its state (see the template
	   note). */
	.window-body {
		flex: 1;
		display: flex;
		flex-direction: column;
		min-height: 0;
		min-width: 0;
	}

	.window-body.body-hidden {
		display: none;
	}

	.assistant-window.maximized .window-header {
		cursor: default;
	}

	.window-header {
		display: flex;
		align-items: center;
		gap: 8px;
		height: 40px;
		padding: 0 10px;
		border-bottom: 1px solid var(--border);
		background: var(--surface-2, var(--surface));
		cursor: grab;
		user-select: none;
		flex-shrink: 0;
		touch-action: none;
	}

	.assistant-window.collapsed .window-header {
		border-bottom: none;
	}

	.window-header:active {
		cursor: grabbing;
	}

	.title {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		font-family: var(--font-display);
		font-size: 13px;
		font-weight: 600;
		color: var(--text);
	}

	.badge {
		font-family: var(--font-mono);
		font-size: 10.5px;
		color: var(--text-3);
		background: var(--sunken);
		padding: 2px 7px;
		border-radius: var(--r-sm);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
		max-width: 120px;
	}

	.header-actions {
		display: inline-flex;
		align-items: center;
		position: relative;
		z-index: 5;
		gap: 2px;
		margin-left: auto;
	}

	.icon-btn {
		display: grid;
		place-items: center;
		width: 28px;
		height: 28px;
		border: none;
		border-radius: var(--r-sm);
		background: transparent;
		color: var(--text-3);
		cursor: pointer;
		transition:
			background 0.12s ease,
			color 0.12s ease;
	}

	.icon-btn:hover {
		background: var(--sunken);
		color: var(--text);
	}

	/* ── Edge / corner resize handles ─────────────────────────────────── */
	.resize-handle {
		position: absolute;
		z-index: 3;
		background: transparent;
		transition: background 0.12s ease;
	}
	.resize-handle:hover,
	.resize-handle:active {
		background: var(--accent-weak);
	}
	.resize-handle:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: -2px;
	}

	.resize-left {
		top: 0;
		left: 0;
		width: 6px;
		height: 100%;
		cursor: col-resize;
	}
	.resize-right {
		top: 0;
		right: 0;
		width: 6px;
		height: 100%;
		cursor: col-resize;
	}
	.resize-top {
		top: 0;
		left: 0;
		width: 100%;
		height: 6px;
		cursor: row-resize;
	}
	.resize-bottom {
		bottom: 0;
		left: 0;
		width: 100%;
		height: 6px;
		cursor: row-resize;
	}
	/* Corner handles sit above the edges (z-index 4) so a corner drag wins at
	   the overlap. */
	.resize-tl,
	.resize-tr,
	.resize-bl,
	.resize-br {
		width: 14px;
		height: 14px;
		z-index: 4;
	}
	.resize-tl {
		top: 0;
		left: 0;
		cursor: nwse-resize;
	}
	.resize-tr {
		top: 0;
		right: 0;
		cursor: nesw-resize;
	}
	.resize-bl {
		bottom: 0;
		left: 0;
		cursor: nesw-resize;
	}
	.resize-br {
		bottom: 0;
		right: 0;
		cursor: nwse-resize;
	}
</style>
