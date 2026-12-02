<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';

	/** One pickable target — the flat option shape the picker takes. */
	export type RefOption = { value: string; label: string };

	/**
	 * FilterMultiReference — the chip value control for the `in` operator on a
	 * reference field.
	 *
	 * A searchable multi-pick over the target doctype: the selected ids render
	 * as removable capsules, and the dropdown lists server-driven results for
	 * the typed query. Selections emit as a `string[]` (the `field__in` array;
	 * the wire form JSON-encodes it in `filterParams.ts`). Picks stop at `max`
	 * — the backend `Util::FilterSet::MAX_IN_VALUES` bound, past which an
	 * `__in` array degrades to an always-false clause.
	 */
	let {
		selected = [],
		results = [],
		loading = false,
		max,
		ariaLabel,
		placeholder = m.list_filter_pick_placeholder(),
		labelFor,
		onsearch,
		onadd,
		onremove
	}: {
		/** Currently selected target ids (the `field__in` array). */
		selected?: string[];
		/** Server results for the current query. */
		results?: RefOption[];
		/** True while the server lookup is in flight. */
		loading?: boolean;
		/** Selection cap — further picks disable at the limit. */
		max?: number;
		/** Accessible name for the search input. */
		ariaLabel: string;
		/** Search-input placeholder. */
		placeholder?: string;
		/** The display label of one selected id (falls back to the id). */
		labelFor?: (id: string) => string;
		/** Fires with the typed query (debounce is the parent's job). */
		onsearch?: (q: string) => void;
		/** Fires with one picked target id. */
		onadd?: (id: string) => void;
		/** Fires when the user removes one selected id. */
		onremove?: (id: string) => void;
	} = $props();

	let query = $state('');
	let open = $state(false);
	const listId = `fmr-list-${Math.random().toString(36).slice(2, 10)}`;

	const atCap = $derived(max != null && selected.length >= max);

	const visible = $derived.by(() => {
		// Already-selected rows stay out of the list — a pick is idempotent and
		// the capsule already shows the target.
		const pool = results.filter((r) => !selected.includes(r.value));
		if (!query) return pool;
		const q = query.toLowerCase();
		return pool.filter((r) => r.label.toLowerCase().includes(q));
	});

	function handleInput(e: Event): void {
		query = (e.target as HTMLInputElement).value;
		open = true;
		onsearch?.(query);
	}

	function pick(id: string): void {
		if (atCap) return;
		onadd?.(id);
		query = '';
		// Refresh the browse list so the just-picked row leaves the pool.
		onsearch?.('');
	}
</script>

<div class="fmr" role="group" aria-label={ariaLabel}>
	{#each selected as id (id)}
		<span class="fmr-chip">
			<span class="fmr-chip-label">{labelFor?.(id) ?? id}</span>
			<button
				type="button"
				class="fmr-chip-x"
				aria-label={m.list_filter_remove_value_aria({ value: labelFor?.(id) ?? id })}
				onclick={() => onremove?.(id)}>✕</button
			>
		</span>
	{/each}
	<div class="fmr-search">
		<input
			class="fmr-input"
			role="combobox"
			aria-expanded={open}
			aria-controls={listId}
			aria-autocomplete="list"
			aria-label={ariaLabel}
			placeholder={atCap ? '' : placeholder}
			disabled={atCap}
			value={query}
			oninput={handleInput}
			onfocus={() => {
				open = true;
				onsearch?.(query);
			}}
			onblur={() => (open = false)}
			onkeydown={(e) => {
				if (e.key === 'Enter' && visible.length === 1) {
					e.preventDefault();
					pick(visible[0].value);
				}
			}}
		/>
		{#if loading}
			<span class="fmr-spin" aria-hidden="true">…</span>
		{/if}
		{#if open}
			<div class="fmr-menu menu-surface" role="listbox" id={listId}>
				{#if visible.length === 0}
					<div class="fmr-empty">
						{loading ? m.list_filter_pick_placeholder() : m.list_filter_no_results()}
					</div>
				{:else}
					{#each visible as opt (opt.value)}
						<button
							type="button"
							class="fmr-item menu-item"
							role="option"
							aria-selected="false"
							onmousedown={(e) => {
								// Keep the input focused so the blur that closes the menu
								// does not swallow the pick.
								e.preventDefault();
								pick(opt.value);
							}}
						>
							{opt.label}
						</button>
					{/each}
				{/if}
			</div>
		{/if}
	</div>
</div>

<style>
	.fmr {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		flex-wrap: wrap;
		max-width: 260px;
		font-size: 12.5px;
		color: var(--text);
	}

	.fmr-chip {
		display: inline-flex;
		align-items: center;
		gap: 2px;
		padding: 1px 4px 1px 6px;
		border-radius: var(--r-sm);
		background: var(--surface-2);
		border: 1px solid var(--border);
		max-width: 140px;
	}

	.fmr-chip-label {
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.fmr-chip-x {
		border: none;
		background: none;
		padding: 0 2px;
		font: inherit;
		font-size: 0.85em;
		color: var(--text-3);
		cursor: pointer;
	}

	.fmr-chip-x:hover {
		color: var(--text);
	}

	.fmr-search {
		position: relative;
		display: inline-flex;
		align-items: center;
		gap: 4px;
	}

	.fmr-input {
		border: none;
		background: none;
		outline: none;
		font: inherit;
		font-size: 12.5px;
		color: var(--text);
		width: 8ch;
	}

	.fmr-input:focus-visible {
		width: 16ch;
	}

	.fmr-input::placeholder {
		color: var(--text-3);
	}

	.fmr-spin {
		font-size: 0.8em;
		color: var(--text-3);
	}

	.fmr-menu {
		position: absolute;
		top: calc(100% + 4px);
		left: 0;
		min-width: 150px;
		max-height: 240px;
		overflow-y: auto;
		z-index: 1100;
		font-size: 12.5px;
	}

	.fmr-item {
		display: block;
		width: 100%;
		text-align: left;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.fmr-empty {
		padding: 6px 10px;
		color: var(--text-3);
	}
</style>
