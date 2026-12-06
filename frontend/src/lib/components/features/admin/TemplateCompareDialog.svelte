<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X } from '@lucide/svelte';
	import {
		formatPermissionLine,
		mergeTemplates,
		diffPermissionLines,
		type TemplateContentLike
	} from './roleTemplates.js';
	import type { PermissionRaw } from './rbacModel.js';
	import { normalizeVisibleTags } from '$lib/iam/roleTags.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * TemplateCompareDialog — what changed since the detach.
	 *
	 * A custom role carries `derived_from`; the templates it lists may have
	 * moved on. The dialog merges the *current* template documents and diffs
	 * them against the role's hand-authored rights, so the user can judge
	 * whether a rebuild would pull useful changes in.
	 */

	let {
		open = $bindable(false),
		roleName = '',
		/** The templates the role came from, in `derived_from.refs` order. */
		templates = [],
		refs = [],
		/** The role's current hand-authored permissions. */
		rolePermissions = []
	}: {
		open?: boolean;
		roleName?: string;
		templates?: TemplateContentLike[];
		refs?: string[];
		rolePermissions?: PermissionRaw[];
	} = $props();

	const diff = $derived.by(() => {
		if (!open) return null;
		const merged = mergeTemplates(templates, refs);
		const lines = diffPermissionLines(rolePermissions, merged.permissions);
		// Per-key tag diff, rendered as `key:tag` strings.
		const current = normalizeVisibleTags(null);
		const proposed = merged.visible_tags;
		const keys = new Set([...Object.keys(current), ...Object.keys(proposed)]);
		const tagsAdded: string[] = [];
		const tagsRemoved: string[] = [];
		for (const key of keys) {
			const c = new Set(current[key] ?? []);
			const p = new Set(proposed[key] ?? []);
			for (const t of p) if (!c.has(t)) tagsAdded.push(`${key} — ${t}`);
			for (const t of c) if (!p.has(t)) tagsRemoved.push(`${key} — ${t}`);
		}
		return { lines, tagsAdded, tagsRemoved };
	});
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="cmp-overlay" />
		<Dialog.Content class="cmp-content">
			<Dialog.Title class="cmp-title">
				{m.rbac_compare_title({ name: roleName })}
			</Dialog.Title>
			<Dialog.Description class="cmp-desc">
				{m.rbac_compare_desc()}
			</Dialog.Description>
			<Dialog.Close class="cmp-close" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>

			{#if diff}
				<div class="cmp-body">
					{#if diff.lines.added.length === 0 && diff.lines.removed.length === 0 && diff.tagsAdded.length === 0 && diff.tagsRemoved.length === 0}
						<p class="cmp-none">{m.rbac_compare_none()}</p>
					{:else}
						{#if diff.lines.added.length > 0}
							<section>
								<h3 class="cmp-h3 cmp-h3-add">
									{m.rbac_compare_added({ count: diff.lines.added.length })}
								</h3>
								<ul class="cmp-list">
									{#each diff.lines.added as line (formatPermissionLine(line))}
										<li class="cmp-add">{formatPermissionLine(line)}</li>
									{/each}
								</ul>
							</section>
						{/if}
						{#if diff.lines.removed.length > 0}
							<section>
								<h3 class="cmp-h3 cmp-h3-remove">
									{m.rbac_compare_removed({ count: diff.lines.removed.length })}
								</h3>
								<ul class="cmp-list">
									{#each diff.lines.removed as line (formatPermissionLine(line))}
										<li class="cmp-remove">{formatPermissionLine(line)}</li>
									{/each}
								</ul>
							</section>
						{/if}
						{#if diff.tagsAdded.length > 0 || diff.tagsRemoved.length > 0}
							<section>
								<h3 class="cmp-h3">{m.rbac_compare_tags()}</h3>
								<ul class="cmp-list">
									{#each diff.tagsAdded as t (t)}
										<li class="cmp-add">{t}</li>
									{/each}
									{#each diff.tagsRemoved as t (t)}
										<li class="cmp-remove">{t}</li>
									{/each}
								</ul>
							</section>
						{/if}
					{/if}
				</div>
			{/if}

			<footer class="cmp-foot">
				<Dialog.Close class="cmp-ok" title={m.common_close()}>{m.common_close()}</Dialog.Close>
			</footer>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.cmp-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(15, 18, 24, 0.4);
		z-index: 100;
	}
	:global(.cmp-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(560px, 92vw);
		max-height: 80vh;
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg, 12px);
		box-shadow: 0 12px 40px rgba(0, 0, 0, 0.25);
		z-index: 101;
		padding: 22px;
		gap: 12px;
	}
	:global(.cmp-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
		padding-right: 28px;
	}
	:global(.cmp-desc) {
		font-size: 12.5px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}
	:global(.cmp-close) {
		position: absolute;
		top: 14px;
		right: 14px;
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
	:global(.cmp-close:hover) {
		background: var(--surface-2);
		color: var(--text);
	}
	.cmp-body {
		flex: 1 1 auto;
		overflow-y: auto;
		display: flex;
		flex-direction: column;
		gap: 14px;
		min-height: 0;
	}
	.cmp-none {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
	}
	.cmp-h3 {
		margin: 0 0 4px;
		font-size: 12px;
		font-weight: 700;
		letter-spacing: 0.04em;
		text-transform: uppercase;
		color: var(--text-2);
	}
	.cmp-h3-add {
		color: var(--accent-ink);
	}
	.cmp-h3-remove {
		color: var(--danger);
	}
	.cmp-list {
		margin: 0;
		padding: 0;
		list-style: none;
		display: flex;
		flex-direction: column;
		gap: 3px;
	}
	.cmp-list li {
		font-family: var(--font-mono);
		font-size: 12px;
		padding: 3px 8px;
		border-radius: var(--r-sm, 6px);
		background: var(--surface-2);
	}
	.cmp-add {
		color: var(--accent-ink);
	}
	.cmp-remove {
		color: var(--danger);
		text-decoration: line-through;
	}
	.cmp-foot {
		display: flex;
		justify-content: flex-end;
	}
	:global(.cmp-ok) {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		border-radius: var(--r);
		padding: 8px 16px;
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text);
		cursor: pointer;
	}
	:global(.cmp-ok:hover) {
		background: var(--surface-2);
	}
</style>
