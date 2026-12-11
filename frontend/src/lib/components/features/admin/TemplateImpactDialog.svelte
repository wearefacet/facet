<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X, ChevronDown, ChevronRight } from '@lucide/svelte';
	import { formatPermissionLine } from './roleTemplates.js';
	import type { PermissionRaw } from './rbacModel.js';
	import type { TemplateImpact } from '$lib/iam/roleTemplateApi.js';
	import { humanizeRoleName, roleDocIdToName } from '$lib/authorization/roleMembership.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * TemplateImpactDialog — the pre-save preview for a used template
	 * (`doc/frontend/access-roles.md` → Template editor and templates
	 * page). The backend impact endpoint answers, per composed role that
	 * references the template: lines added and removed, visible tags added
	 * and removed, member count, and whether the change widens the role.
	 * Confirming lets the host issue the template write; the propagation
	 * re-merges every listed role in the same transaction.
	 */

	let {
		open = $bindable(false),
		templateLabel = '',
		impact = null,
		saving = false,
		onconfirm
	}: {
		open?: boolean;
		templateLabel?: string;
		/** The impact endpoint's response, or null while loading. */
		impact?: TemplateImpact | null;
		saving?: boolean;
		onconfirm?: () => void;
	} = $props();

	let expandedRole = $state<string | null>(null);

	function toggleExpand(role: string) {
		expandedRole = expandedRole === role ? null : role;
	}

	function lineText(line: PermissionRaw): string {
		return formatPermissionLine(line);
	}

	const totalMembers = $derived((impact?.roles ?? []).reduce((acc, r) => acc + r.members, 0));
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="imp-overlay" />
		<Dialog.Content class="imp-content">
			<Dialog.Title class="imp-title">
				{m.rbac_impact_title({ name: templateLabel })}
			</Dialog.Title>
			<Dialog.Description class="imp-desc">
				{m.rbac_impact_desc({ roles: (impact?.roles ?? []).length, members: totalMembers })}
			</Dialog.Description>
			<Dialog.Close class="imp-close" title={m.common_close()} disabled={saving}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>

			{#if !impact}
				<p class="imp-loading">{m.common_loading()}</p>
			{:else if impact.roles.length === 0}
				<p class="imp-none">{m.rbac_impact_none()}</p>
			{:else}
				<div class="imp-table" role="table" aria-label={m.rbac_impact_table_aria()}>
					<div class="imp-row imp-head" role="row">
						<span role="columnheader">{m.rbac_impact_col_role()}</span>
						<span role="columnheader">{m.rbac_impact_col_members()}</span>
						<span role="columnheader">{m.rbac_impact_col_change()}</span>
					</div>
					{#each impact.roles as entry (entry.role)}
						{@const name = humanizeRoleName(roleDocIdToName(entry.role))}
						<div class="imp-row" role="row">
							<span class="imp-role" role="cell">{name}</span>
							<span class="imp-members" role="cell">{entry.members}</span>
							<span class="imp-change" role="cell">
								<button
									type="button"
									class="imp-change-btn"
									aria-expanded={expandedRole === entry.role}
									disabled={entry.lines_added.length === 0 &&
										entry.lines_removed.length === 0 &&
										entry.tags_added.length === 0 &&
										entry.tags_removed.length === 0}
									onclick={() => toggleExpand(entry.role)}
								>
									{#if expandedRole === entry.role}
										<ChevronDown size={12} strokeWidth={2} aria-hidden="true" />
									{:else}
										<ChevronRight size={12} strokeWidth={2} aria-hidden="true" />
									{/if}
									{m.rbac_impact_change_summary({
										added: entry.lines_added.length,
										removed: entry.lines_removed.length
									})}
								</button>
							</span>
							<span class="imp-effect" class:imp-widens={entry.widens} role="cell">
								{entry.widens ? m.rbac_impact_widens() : m.rbac_impact_no_change()}
							</span>
							{#if expandedRole === entry.role}
								<div class="imp-detail" role="cell">
									<ul class="imp-list">
										{#each entry.lines_added as line, i (i)}
											<li class="imp-add">{lineText(line)}</li>
										{/each}
										{#each entry.lines_removed as line, i (i)}
											<li class="imp-remove">{lineText(line)}</li>
										{/each}
										{#each entry.tags_added as tag (tag)}
											<li class="imp-add">{tag}</li>
										{/each}
										{#each entry.tags_removed as tag (tag)}
											<li class="imp-remove">{tag}</li>
										{/each}
									</ul>
								</div>
							{/if}
						</div>
					{/each}
				</div>
			{/if}

			<footer class="imp-foot">
				<button type="button" class="imp-cancel" onclick={() => (open = false)} disabled={saving}>
					{m.common_cancel()}
				</button>
				<button
					type="button"
					class="imp-confirm"
					onclick={() => onconfirm?.()}
					disabled={saving || !impact}
				>
					{saving
						? m.common_saving()
						: m.rbac_impact_confirm({ roles: (impact?.roles ?? []).length })}
				</button>
			</footer>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.imp-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(15, 18, 24, 0.4);
		z-index: 100;
	}
	:global(.imp-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(640px, 94vw);
		max-height: 82vh;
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
	:global(.imp-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
		padding-right: 28px;
	}
	:global(.imp-desc) {
		font-size: 12.5px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}
	:global(.imp-close) {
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
	:global(.imp-close:hover) {
		background: var(--surface-2);
		color: var(--text);
	}
	.imp-loading,
	.imp-none {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
	}
	.imp-table {
		flex: 1 1 auto;
		overflow-y: auto;
		min-height: 0;
		display: flex;
		flex-direction: column;
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
	}
	.imp-row {
		display: grid;
		grid-template-columns: 1.4fr 0.5fr 1.6fr 0.7fr;
		gap: 8px;
		align-items: center;
		padding: 8px 12px;
		border-bottom: 1px solid var(--border);
		font-size: 12.5px;
	}
	.imp-row:last-child {
		border-bottom: none;
	}
	.imp-head {
		background: var(--surface-2);
		font-size: 11px;
		font-weight: 700;
		letter-spacing: 0.05em;
		text-transform: uppercase;
		color: var(--text-3);
		position: sticky;
		top: 0;
	}
	.imp-role {
		font-family: var(--font-mono);
		color: var(--text);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.imp-members {
		color: var(--text-2);
	}
	.imp-change-btn {
		display: inline-flex;
		align-items: center;
		gap: 3px;
		border: none;
		background: none;
		color: var(--text-2);
		font-size: 12px;
		cursor: pointer;
		padding: 2px 4px;
		border-radius: var(--r-sm, 4px);
	}
	.imp-change-btn:hover:not(:disabled) {
		color: var(--text);
		background: var(--surface-2);
	}
	.imp-change-btn:disabled {
		cursor: default;
		color: var(--text-3);
	}
	.imp-effect {
		font-size: 12px;
		color: var(--text-3);
		text-align: right;
		white-space: nowrap;
	}
	.imp-widens {
		color: var(--accent-ink);
		font-weight: 700;
	}
	.imp-detail {
		grid-column: 1 / -1;
		padding: 4px 0 6px 20px;
	}
	.imp-list {
		margin: 0;
		padding: 0;
		list-style: none;
		display: flex;
		flex-direction: column;
		gap: 2px;
	}
	.imp-list li {
		font-family: var(--font-mono);
		font-size: 11.5px;
	}
	.imp-add {
		color: var(--accent-ink);
	}
	.imp-add::before {
		content: '+ ';
	}
	.imp-remove {
		color: var(--danger);
	}
	.imp-remove::before {
		content: '− ';
	}
	.imp-foot {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
	}
	.imp-cancel {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		border-radius: var(--r);
		padding: 8px 14px;
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text);
		cursor: pointer;
	}
	.imp-cancel:hover:not(:disabled) {
		background: var(--surface-2);
	}
	.imp-confirm {
		border: none;
		background: var(--accent);
		color: var(--on-accent);
		border-radius: var(--r);
		padding: 8px 16px;
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}
	.imp-confirm:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}
</style>
