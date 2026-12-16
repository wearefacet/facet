<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<!--
	The reference editor — mounts the platform's `ReferencePicker` in forced
	mode with the field's declared `filter` merged into the search (the
	kanban-lane pattern). The picker's own keys stay live: while its results
	menu is open, Enter picks the highlighted record and Escape only closes
	the menu — the wrapper steps aside by asking the picker (the portalled
	menu lives outside this subtree, so a DOM walk cannot answer). A picked
	record lands in the binding; the next Enter commits the cell.

	The wrapper answers at the capture phase: the chip's own Enter re-opens
	the search in the form flow, so the commit decision must run before the
	chip sees the key. The same capture path carries the spreadsheet's
	type-to-replace — a printable char typed on the chip drops straight into
	the record search with that char as the query, and ArrowDown opens the
	browse list.

	The mount hand-over follows the same norm: a seed char starts in the
	search (the picker's `startInSearch`); without a seed the stored chip
	takes the focus — Enter opens the search, ✕ clears. The picker's record
	menu portals to the document body: the grid's cell box and scroll
	container would clip it.

	Without a driver the picker cannot search; the editor degrades to a bare
	text input over the stored token.
-->

<script lang="ts">
	import type { CellEditorProps } from './types.js';
	import { tick } from 'svelte';
	import ReferencePicker from '$lib/components/primitives/forms/ReferencePicker.svelte';

	let {
		field,
		value,
		seed = null,
		label,
		driver,
		ondraft,
		oncommit,
		oncancel
	}: CellEditorProps = $props();

	let rootEl = $state<HTMLElement | null>(null);
	let pickerApi: { isMenuOpen(): boolean; startSearch(q: string): void } | null = $state(null);
	// svelte-ignore state_referenced_locally — seed-only: the editor mounts
	// fresh per open; the binding seeds from the stored token, then the
	// picker owns it.
	let draft = $state(typeof value === 'string' ? value : '');

	const ariaLabel = $derived(label ?? field.title ?? field.key);

	$effect(() => {
		const v = draft;
		ondraft?.(v === '' ? null : v, true);
	});

	// Mount hand-over — deferred one tick: the parent's effects run before
	// the picker's own mount pass, so an immediate hand-over would focus the
	// pre-hydration search input, which the stored chip then replaces. After
	// the tick the chip (or the empty-cell input) is final. With a seed the
	// picker's startInSearch hand-over owns the focus.
	let armed = false;
	$effect(() => {
		if (armed || !rootEl) return;
		armed = true;
		void tick().then(() => {
			if (seed != null) return;
			const input = rootEl?.querySelector<HTMLInputElement>('.ref-input');
			if (input) input.focus({ preventScroll: true });
			else rootEl?.querySelector<HTMLElement>('.ref-rec')?.focus({ preventScroll: true });
		});
	});

	/** The picker's record menu is open — its own keys own the event. */
	function menuOpen(): boolean {
		return pickerApi?.isMenuOpen() ?? false;
	}

	/** Mount action for the degrade input — focus it on open. */
	function focusInputAction(node: HTMLInputElement): void {
		node.focus({ preventScroll: true });
	}

	/** Capture-phase keys — the commit and cancel decisions run before the
	 *  picker's own handlers: the chip's Enter re-opens the search (the form
	 *  flow), and only a closed menu means the cell commits or cancels. */
	function handleKeydownCapture(e: KeyboardEvent): void {
		if (e.isComposing || e.metaKey || e.ctrlKey || e.altKey) return;
		const key = e.key;
		// The search input owns its keys (the picker's combobox rules); the
		// degrade input has no picker above it, so its keys fall through.
		if (driver && e.target instanceof HTMLInputElement) return;
		if (key === 'Enter' || key === 'Tab') {
			if (driver && menuOpen()) return; // the picker picks the highlighted record
			e.preventDefault();
			e.stopPropagation();
			oncommit(draft === '' ? null : draft, key === 'Enter' ? 'down' : e.shiftKey ? null : 'right');
		} else if (key === 'Escape') {
			if (driver && menuOpen()) return; // the picker closes its menu first
			e.preventDefault();
			e.stopPropagation();
			oncancel();
		} else if (key.length === 1 && pickerApi) {
			// Type on the stored chip — straight into the record search, the
			// typed char as the query.
			e.preventDefault();
			e.stopPropagation();
			pickerApi.startSearch(key);
		} else if (key === 'ArrowDown' && pickerApi) {
			// ArrowDown on the chip opens the browse list (the combobox norm).
			e.preventDefault();
			e.stopPropagation();
			pickerApi.startSearch('');
		}
	}
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div class="ref-editor" bind:this={rootEl} onkeydowncapture={handleKeydownCapture}>
	{#if driver}
		<ReferencePicker
			bind:value={draft}
			bind:this={pickerApi}
			doctype={field.doctype}
			filter={field.filter}
			{driver}
			placeholder={ariaLabel}
			hideType
			portalMenus
			startInSearch={seed ?? null}
		/>
	{:else}
		<input
			use:focusInputAction
			class="ref-plain"
			type="text"
			bind:value={draft}
			aria-label={ariaLabel}
		/>
	{/if}
</div>

<style>
	.ref-editor {
		flex: 1;
		min-width: 0;
		height: 100%;
		display: flex;
		align-items: center;
	}

	.ref-editor :global(.ref-wrap) {
		flex: 1;
		min-width: 0;
		border: none;
		background: none;
		padding: 0;
		box-shadow: none;
	}

	.ref-editor :global(.ref-input) {
		font-size: 13px;
		padding: 0;
		background: none;
		border: none;
		height: 100%;
	}

	.ref-editor :global(.ref-menu) {
		z-index: 45;
	}

	.ref-plain {
		flex: 1;
		min-width: 0;
		height: 100%;
		border: none;
		background: none;
		font-family: var(--font-mono);
		font-size: 12.5px;
		color: var(--text);
		outline: none;
		padding: 0;
	}
</style>
