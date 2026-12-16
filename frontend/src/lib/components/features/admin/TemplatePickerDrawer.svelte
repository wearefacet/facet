<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X, ChevronDown, ChevronRight, Package } from '@lucide/svelte';
	import {
		mergeTemplates,
		diffPermissionLines,
		templateDotColor,
		type TemplateContentLike
	} from './roleTemplates.js';
	import type { PermissionRaw } from './rbacModel.js';
	import type { RoleTemplateSource } from '$lib/iam/content.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * TemplatePickerDrawer — the template chooser behind `+ Add template`
	 * (a composed role's built-from strip) and `+ Build from templates`
	 * (a custom role's strip).
	 *
	 * Lists the app's templates in two groups — *Created here* and *From
	 * packages* (by `source`) — with search. Ticking a template previews the
	 * live diff against the current rights: rights added, widened, removed
	 * (expandable per doctype). Apply hands the full ordered selection back
	 * to the host; the host decides what the save writes (`template_refs`).
	 */

	export interface PickerTemplate {
		name: string;
		label: string;
		description?: string;
		source?: RoleTemplateSource | null;
		rightsCount: number;
		/** How many live roles follow this template. */
		usedBy: number;
		/** The template document content the preview merge reads. */
		content: TemplateContentLike;
	}

	let {
		open = $bindable(false),
		templates = [],
		selected = [],
		currentPermissions = [],
		onapply
	}: {
		open?: boolean;
		/** The candidate templates (including already-followed ones). */
		templates?: PickerTemplate[];
		/** The current selection (pre-ticked, not diffed). */
		selected?: string[];
		/** The role's current merged permissions — the diff baseline. */
		currentPermissions?: PermissionRaw[];
		onapply?: (refs: string[]) => void;
	} = $props();

	let search = $state('');
	let picked = $state<string[]>([]);

	// Resync the working selection each time the drawer opens.
	$effect(() => {
		if (open) {
			picked = [...selected];
			search = '';
		}
	});

	const q = $derived(search.trim().toLowerCase());
	const filtered = $derived(
		q
			? templates.filter(
					(t) =>
						t.label.toLowerCase().includes(q) ||
						t.name.toLowerCase().includes(q) ||
						(t.description ?? '').toLowerCase().includes(q)
				)
			: templates
	);
	const createdHere = $derived(filtered.filter((t) => !t.source?.package));
	const fromPackages = $derived(filtered.filter((t) => t.source?.package));

	// ── Live diff per candidate ───────────────────────────────────────────
	// The proposed rights = the working set plus every ticked template,
	// merged in selection order, diffed against the role's current grants.

	const nextNames = $derived([...selected, ...picked.filter((n) => !selected.includes(n))]);

	const diffByTemplate = $derived.by(() => {
		const out = new Map<
			string,
			{ added: number; widened: number; removed: number; byDoctype: Map<string, string[]> }
		>();
		for (const t of templates) {
			if (selected.includes(t.name)) continue;
			const withCandidate = [...nextNames, t.name];
			const docs = withCandidate.map(
				(name) => templates.find((x) => x.name === name)?.content ?? { permissions: [] }
			);
			const proposed = mergeTemplates(docs, withCandidate).permissions;
			const diff = diffPermissionLines(currentPermissions, proposed);
			const byDoctype = new Map<string, string[]>();
			for (const line of diff.added) {
				const arr = byDoctype.get(line.on) ?? (byDoctype.set(line.on, []), byDoctype.get(line.on)!);
				arr.push(`${line.action} ${formatScopes(line)}`);
			}
			out.set(t.name, {
				added: diff.added.length,
				widened: diff.widened,
				removed: diff.removed.length,
				byDoctype
			});
		}
		return out;
	});

	function formatScopes(line: PermissionRaw): string {
		const scope = line.scope ?? [];
		return scope.length === 0 ? 'All' : scope.join(' · ');
	}

	// ── Per-candidate expanders ───────────────────────────────────────────
	let expandedKey = $state<string | null>(null);

	function toggleExpand(key: string) {
		expandedKey = expandedKey === key ? null : key;
	}

	function toggle(name: string) {
		if (picked.includes(name)) picked = picked.filter((n) => n !== name);
		else picked = [...picked, name];
	}

	function apply() {
		// Existing refs keep their order; newly picked ones append in tick order.
		const kept = selected.filter((n) => picked.includes(n));
		const added = picked.filter((n) => !selected.includes(n));
		onapply?.([...kept, ...added]);
		open = false;
	}
</script>

{#snippet row(t: PickerTemplate)}
	{@const diff = diffByTemplate.get(t.name)}
	{@const isPicked = picked.includes(t.name)}
	{@const isSelected = selected.includes(t.name)}
	<div class="tpl-row" class:tpl-row-picked={isPicked || isSelected}>
		<label class="tpl-row-main">
			<input
				type="checkbox"
				checked={isPicked || isSelected}
				disabled={isSelected}
				onchange={() => toggle(t.name)}
			/>
			<span class="tpl-dot" style="background: {templateDotColor(t.name)}" aria-hidden="true"
			></span>
			<span class="tpl-row-text">
				<span class="tpl-row-label">{t.label}</span>
				{#if t.description}
					<span class="tpl-row-desc">{t.description}</span>
				{/if}
				<span class="tpl-row-meta">
					{m.rbac_picker_rights({ count: t.rightsCount })}
					· {m.rbac_picker_used_by({ count: t.usedBy })}
					{#if t.source?.package}
						· <Package size={11} strokeWidth={2} aria-hidden="true" /> {t.source.package}
					{/if}
				</span>
			</span>
		</label>
		{#if diff && (diff.added > 0 || diff.widened > 0 || diff.removed > 0)}
			<div class="tpl-diff">
				<button
					type="button"
					class="tpl-diff-pill"
					class:tpl-diff-widens={diff.widened > 0}
					aria-expanded={expandedKey === t.name}
					onclick={() => toggleExpand(t.name)}
				>
					{#if expandedKey === t.name}
						<ChevronDown size={12} strokeWidth={2} aria-hidden="true" />
					{:else}
						<ChevronRight size={12} strokeWidth={2} aria-hidden="true" />
					{/if}
					{m.rbac_picker_diff({
						added: diff.added,
						widened: diff.widened,
						removed: diff.removed
					})}
				</button>
				{#if expandedKey === t.name && diff.byDoctype.size > 0}
					<ul class="tpl-diff-detail">
						{#each [...diff.byDoctype.entries()] as [on, lines] (on)}
							<li>
								<span class="tpl-diff-on">{on}</span>
								<span class="tpl-diff-lines">{lines.join(', ')}</span>
							</li>
						{/each}
					</ul>
				{/if}
			</div>
		{/if}
	</div>
{/snippet}

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="tpl-picker-overlay" />
		<Dialog.Content class="tpl-picker-content">
			<header class="tpl-picker-head">
				<Dialog.Title class="tpl-picker-title">{m.rbac_picker_title()}</Dialog.Title>
				<Dialog.Description class="tpl-picker-desc">
					{m.rbac_picker_desc()}
				</Dialog.Description>
				<Dialog.Close class="tpl-picker-close" title={m.common_close()}>
					<X size={16} stroke-width={1.8} />
				</Dialog.Close>
			</header>

			<input
				type="search"
				class="tpl-picker-search"
				placeholder={m.rbac_picker_search_placeholder()}
				aria-label={m.rbac_picker_search_placeholder()}
				bind:value={search}
			/>

			<div class="tpl-picker-list">
				{#if filtered.length === 0}
					<p class="tpl-picker-empty">{m.rbac_picker_empty()}</p>
				{/if}
				{#if createdHere.length > 0}
					<h3 class="tpl-picker-group">{m.rbac_picker_group_here()}</h3>
					{#each createdHere as t (t.name)}
						{@render row(t)}
					{/each}
				{/if}
				{#if fromPackages.length > 0}
					<h3 class="tpl-picker-group">{m.rbac_picker_group_packages()}</h3>
					{#each fromPackages as t (t.name)}
						{@render row(t)}
					{/each}
				{/if}
			</div>

			<footer class="tpl-picker-foot">
				<span class="tpl-picker-count">
					{m.rbac_picker_selected_count({ count: picked.length })}
				</span>
				<div class="tpl-picker-actions">
					<button type="button" class="tpl-cancel" onclick={() => (open = false)}>
						{m.common_cancel()}
					</button>
					<button type="button" class="tpl-apply" onclick={apply}>
						{m.rbac_picker_apply()}
					</button>
				</div>
			</footer>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.tpl-picker-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(15, 18, 24, 0.35);
		z-index: 100;
	}
	:global(.tpl-picker-content) {
		position: fixed;
		top: 0;
		right: 0;
		bottom: 0;
		width: min(460px, 92vw);
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border-left: 1px solid var(--border);
		box-shadow: -12px 0 40px rgba(0, 0, 0, 0.18);
		z-index: 101;
		padding: 20px;
		gap: 12px;
		overflow: hidden;
	}
	.tpl-picker-head {
		display: flex;
		flex-direction: column;
		gap: 4px;
		position: relative;
		padding-right: 28px;
	}
	:global(.tpl-picker-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
	}
	:global(.tpl-picker-desc) {
		font-size: 12.5px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}
	:global(.tpl-picker-close) {
		position: absolute;
		top: 0;
		right: 0;
		width: 28px;
		height: 28px;
		display: grid;
		place-items: center;
		border: none;
		border-radius: var(--r);
		background: none;
		color: var(--text-3);
		cursor: pointer;
	}
	:global(.tpl-picker-close:hover) {
		background: var(--surface-2);
		color: var(--text);
	}
	.tpl-picker-search {
		width: 100%;
		box-sizing: border-box;
		padding: 8px 12px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-size: 13px;
	}
	.tpl-picker-search:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}
	.tpl-picker-list {
		flex: 1 1 auto;
		overflow-y: auto;
		display: flex;
		flex-direction: column;
		gap: 8px;
		min-height: 0;
	}
	.tpl-picker-group {
		margin: 8px 0 0;
		font-size: 11px;
		font-weight: 700;
		letter-spacing: 0.06em;
		text-transform: uppercase;
		color: var(--text-3);
	}
	.tpl-picker-empty {
		font-size: 13px;
		color: var(--text-3);
		padding: 12px 0;
	}
	.tpl-row {
		display: flex;
		flex-direction: column;
		gap: 6px;
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		padding: 10px 12px;
		background: var(--surface);
	}
	.tpl-row-picked {
		border-color: color-mix(in srgb, var(--accent) 55%, var(--border));
		background: color-mix(in srgb, var(--accent-weak) 35%, var(--surface));
	}
	.tpl-row-main {
		display: flex;
		align-items: flex-start;
		gap: 9px;
		cursor: pointer;
	}
	.tpl-row-main input {
		margin-top: 3px;
		accent-color: var(--accent);
	}
	.tpl-dot {
		width: 8px;
		height: 8px;
		border-radius: 50%;
		flex: none;
		margin-top: 5px;
	}
	.tpl-row-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
		min-width: 0;
	}
	.tpl-row-label {
		font-size: 13.5px;
		font-weight: 600;
		color: var(--text);
	}
	.tpl-row-desc {
		font-size: 12.5px;
		color: var(--text-2);
		display: -webkit-box;
		-webkit-line-clamp: 2;
		line-clamp: 2;
		-webkit-box-orient: vertical;
		overflow: hidden;
	}
	.tpl-row-meta {
		font-size: 11.5px;
		color: var(--text-3);
		display: inline-flex;
		align-items: center;
		gap: 4px;
		flex-wrap: wrap;
	}
	.tpl-diff {
		display: flex;
		flex-direction: column;
		gap: 4px;
		padding-left: 30px;
	}
	.tpl-diff-pill {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		align-self: flex-start;
		font-family: var(--font-mono);
		font-size: 11.5px;
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
		border-radius: var(--r-pill, 999px);
		padding: 3px 10px;
		cursor: pointer;
	}
	.tpl-diff-pill:hover {
		color: var(--text);
	}
	.tpl-diff-widens {
		color: var(--accent-ink);
		border-color: color-mix(in srgb, var(--accent) 55%, var(--border));
		background: var(--accent-weak);
		font-weight: 600;
	}
	.tpl-diff-detail {
		margin: 0;
		padding: 4px 0 0 10px;
		display: flex;
		flex-direction: column;
		gap: 3px;
		list-style: none;
	}
	.tpl-diff-detail li {
		display: flex;
		gap: 8px;
		font-size: 12px;
	}
	.tpl-diff-on {
		font-family: var(--font-mono);
		color: var(--text-2);
		white-space: nowrap;
	}
	.tpl-diff-lines {
		color: var(--text-3);
	}
	.tpl-picker-foot {
		display: flex;
		align-items: center;
		gap: 10px;
		border-top: 1px solid var(--border);
		padding-top: 12px;
	}
	.tpl-picker-count {
		font-size: 12.5px;
		color: var(--text-3);
		margin-right: auto;
	}
	.tpl-picker-actions {
		display: flex;
		gap: 8px;
	}
	.tpl-cancel {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		border-radius: var(--r);
		padding: 8px 14px;
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text);
		cursor: pointer;
	}
	.tpl-cancel:hover {
		background: var(--surface-2);
	}
	.tpl-apply {
		border: none;
		background: var(--accent);
		color: var(--on-accent);
		border-radius: var(--r);
		padding: 8px 16px;
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}
	.tpl-apply:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}
</style>
