<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Plus, X } from '@lucide/svelte';
	import { templateDotColor } from './roleTemplates.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * RbacTagChips — the field-tag chip control shared by the grants matrix.
	 *
	 * Three render modes, driven by the props:
	 *
	 * - **Display** (default) — read-only chips. Each chip carries an origin
	 *   dot per contributing template (when `showOrigins`) and a tooltip:
	 *   `tooltipFor(tag)` when the host supplies one (the per-doctype
	 *   "unlocks fields" text), else the origin names ("from Sales rep").
	 * - **Editable** (`editable`) — adds a remove button per chip and a
	 *   trailing input that appends on Enter, comma, or blur. Changes flow
	 *   through `onchange` with the full next array — the component stays
	 *   controlled, so the host owns the state (the matrix forwards to the
	 *   working `visible_tags` map).
	 * - **Intercepting** (`onInterceptEdit`) — chips render as buttons that
	 *   fire the callback instead of mutating. A composed role uses this to
	 *   open its detach bar: touching a tag control is a rights change.
	 */

	let {
		tags,
		originMap = null,
		showOrigins = false,
		tooltipFor = null,
		editable = false,
		onInterceptEdit = null,
		onchange = null,
		inputLabel
	}: {
		/** The tag values to display. */
		tags: string[];
		/** Per-tag contributing template names (composed mode). */
		originMap?: Record<string, string[]> | null;
		/** Render the origin dots + origin tooltips. */
		showOrigins?: boolean;
		/** Per-tag tooltip override (e.g. the fields a tag unlocks). */
		tooltipFor?: ((tag: string) => string | undefined) | null;
		/** Render the remove buttons + add input. */
		editable?: boolean;
		/** When set, chip clicks fire it instead of editing (composed mode). */
		onInterceptEdit?: (() => void) | null;
		/** Receives the full next array on every edit (editable mode). */
		onchange?: ((tags: string[]) => void) | null;
		/** Accessible label for the add-tag input. */
		inputLabel?: string;
	} = $props();

	let draft = $state('');

	const showDots = $derived(showOrigins && originMap !== null);

	function originNames(tag: string): string[] {
		return originMap?.[tag] ?? [];
	}

	function chipTitle(tag: string): string | undefined {
		const custom = tooltipFor?.(tag);
		if (custom) return custom;
		if (showDots) {
			const names = originNames(tag);
			if (names.length > 0) return m.rbac_tag_origin_from({ names: names.join(' · ') });
		}
		return undefined;
	}

	function commit() {
		const v = draft.trim();
		if (!v || !onchange) return;
		if (tags.includes(v)) {
			draft = '';
			return;
		}
		draft = '';
		onchange([...tags, v]);
	}

	function remove(tag: string) {
		if (!onchange) return;
		onchange(tags.filter((t) => t !== tag));
	}

	function onKeydown(e: KeyboardEvent) {
		if (e.key === 'Enter' || e.key === ',') {
			e.preventDefault();
			commit();
		} else if (e.key === 'Backspace' && draft === '' && tags.length > 0 && onchange) {
			onchange(tags.slice(0, -1));
		}
	}
</script>

<div class="tag-chips">
	{#each tags as tag (tag)}
		<span class="tag-chip" class:tag-chip-wild={tag === '*'}>
			{#if onInterceptEdit}
				<button
					type="button"
					class="tag-chip-body"
					title={chipTitle(tag)}
					onclick={() => onInterceptEdit()}
				>
					<span class="tag-chip-name">{tag}</span>
					{#if showDots}
						{#each originNames(tag) as name (name)}
							<span class="tag-dot" style="background: {templateDotColor(name)}" aria-hidden="true"
							></span>
						{/each}
					{/if}
				</button>
			{:else}
				<span class="tag-chip-body" title={chipTitle(tag)}>
					<span class="tag-chip-name">{tag}</span>
					{#if showDots}
						{#each originNames(tag) as name (name)}
							<span class="tag-dot" style="background: {templateDotColor(name)}" aria-hidden="true"
							></span>
						{/each}
					{/if}
				</span>
			{/if}
			{#if editable && onchange}
				<button
					type="button"
					class="tag-chip-remove"
					aria-label={m.rbac_tag_remove_aria({ tag })}
					onclick={() => remove(tag)}
				>
					<X size={11} strokeWidth={2.2} aria-hidden="true" />
				</button>
			{/if}
		</span>
	{/each}
	{#if editable && onchange}
		<input
			type="text"
			class="tag-input"
			aria-label={inputLabel ?? m.rbac_tag_add_aria()}
			bind:value={draft}
			onkeydown={onKeydown}
			onblur={commit}
		/>
		<button type="button" class="tag-add" aria-label={m.rbac_tag_add_aria()} onclick={commit}>
			<Plus size={13} strokeWidth={2} aria-hidden="true" />
		</button>
	{/if}
	{#if tags.length === 0 && !editable}
		<span class="tag-empty">{m.rbac_tag_empty()}</span>
	{/if}
</div>

<style>
	.tag-chips {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 6px;
		min-height: 26px;
	}
	.tag-chip {
		display: inline-flex;
		align-items: center;
		gap: 2px;
		font-family: var(--font-mono);
		font-size: 12px;
		border: 1px solid var(--border);
		border-radius: var(--r-sm, 6px);
		padding: 2px 4px 2px 8px;
		background: var(--surface);
		color: var(--text);
	}
	.tag-chip-wild {
		border-color: color-mix(in srgb, var(--accent) 55%, var(--border));
		background: var(--accent-weak);
		color: var(--accent-ink);
		font-weight: 600;
	}
	.tag-chip-body {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		border: none;
		background: none;
		padding: 0;
		font: inherit;
		color: inherit;
		text-align: left;
	}
	button.tag-chip-body {
		cursor: pointer;
		border-radius: var(--r-sm, 4px);
	}
	button.tag-chip-body:hover .tag-chip-name {
		color: var(--accent-ink);
		text-decoration: underline;
	}
	button.tag-chip-body:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}
	.tag-dot {
		width: 7px;
		height: 7px;
		border-radius: 50%;
		flex: none;
	}
	.tag-chip-remove {
		display: inline-flex;
		align-items: center;
		justify-content: center;
		width: 15px;
		height: 15px;
		border: none;
		border-radius: 50%;
		background: transparent;
		color: var(--text-3);
		cursor: pointer;
		flex: none;
	}
	.tag-chip-remove:hover {
		background: var(--surface-2);
		color: var(--danger);
	}
	.tag-input {
		width: 9ch;
		border: 1px dashed var(--border);
		border-radius: var(--r-sm, 6px);
		background: var(--surface);
		color: var(--text);
		font-family: var(--font-mono);
		font-size: 12px;
		padding: 2px 6px;
	}
	.tag-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
		border-style: solid;
	}
	.tag-add {
		display: inline-flex;
		align-items: center;
		justify-content: center;
		width: 22px;
		height: 22px;
		border: 1px solid var(--border);
		border-radius: var(--r-sm, 6px);
		background: var(--surface);
		color: var(--text-3);
		cursor: pointer;
	}
	.tag-add:hover {
		color: var(--text);
		background: var(--surface-2);
	}
	.tag-empty {
		font-size: 12px;
		color: var(--text-3);
		font-style: italic;
	}
</style>
