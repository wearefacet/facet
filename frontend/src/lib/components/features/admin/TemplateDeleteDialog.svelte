<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X } from '@lucide/svelte';
	import { humanizeRoleName, roleDocIdToName } from '$lib/authorization/roleMembership.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * TemplateDeleteDialog — the two-choice resolution for deleting a
	 * template that composed roles still follow (`doc/frontend/access-roles.md`
	 * → Template editor and templates page). The backend answers
	 * `409 template_in_use`; the client picks a resolution and each becomes
	 * a normal role write before the delete:
	 *
	 * - **Detach** — every referencing role becomes custom, keeping its
	 *   current rights (`{template_refs: []}` per role).
	 * - **Remove** — the template ref is dropped and the roles re-merge
	 *   without it: `{template_refs: refs-without-it}` per role, or the
	 *   empty merge as an explicit rights write when no ref remains
	 *   (`templateRemovalWrite` in `roleTemplates.ts`).
	 */

	let {
		open = $bindable(false),
		templateLabel = '',
		referencingRoles = [],
		busy = false,
		onconfirm
	}: {
		open?: boolean;
		templateLabel?: string;
		/** `{ name, members }` per live composed role referencing the template. */
		referencingRoles?: { name: string; members: number }[];
		busy?: boolean;
		onconfirm?: (mode: 'detach' | 'remove') => void;
	} = $props();

	let mode = $state<'detach' | 'remove'>('detach');

	// Reset the choice each open.
	$effect(() => {
		if (open) mode = 'detach';
	});

	const totalMembers = $derived(referencingRoles.reduce((acc, r) => acc + r.members, 0));
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="del-overlay" />
		<Dialog.Content class="del-content">
			<Dialog.Title class="del-title">
				{m.rbac_delete_title({ name: templateLabel })}
			</Dialog.Title>
			<Dialog.Description class="del-desc">
				{m.rbac_delete_in_use({ roles: referencingRoles.length, members: totalMembers })}
			</Dialog.Description>
			<Dialog.Close class="del-close" title={m.common_close()} disabled={busy}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>

			<div class="del-roles" role="list">
				{#each referencingRoles as r (r.name)}
					<span class="del-role" role="listitem">
						{humanizeRoleName(roleDocIdToName(r.name))}
						<span class="del-role-members">{m.rbac_delete_members({ count: r.members })}</span>
					</span>
				{/each}
			</div>

			<fieldset class="del-choices">
				<legend class="del-legend">{m.rbac_delete_choices_legend()}</legend>
				<label class="del-choice">
					<input type="radio" name="tpl-delete-mode" value="detach" bind:group={mode} />
					<span>
						<strong>{m.rbac_delete_detach_label()}</strong>
						<span class="del-choice-hint">{m.rbac_delete_detach_hint()}</span>
					</span>
				</label>
				<label class="del-choice">
					<input type="radio" name="tpl-delete-mode" value="remove" bind:group={mode} />
					<span>
						<strong>{m.rbac_delete_remove_label()}</strong>
						<span class="del-choice-hint">{m.rbac_delete_remove_hint()}</span>
					</span>
				</label>
			</fieldset>

			<footer class="del-foot">
				<button type="button" class="del-cancel" onclick={() => (open = false)} disabled={busy}>
					{m.common_cancel()}
				</button>
				<button
					type="button"
					class="del-confirm"
					class:del-confirm-danger={mode === 'detach'}
					onclick={() => onconfirm?.(mode)}
					disabled={busy}
				>
					{busy ? m.common_deleting() : m.common_delete()}
				</button>
			</footer>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.del-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(15, 18, 24, 0.4);
		z-index: 100;
	}
	:global(.del-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(520px, 92vw);
		max-height: 82vh;
		overflow-y: auto;
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg, 12px);
		box-shadow: 0 12px 40px rgba(0, 0, 0, 0.25);
		z-index: 101;
		padding: 22px;
		gap: 14px;
	}
	:global(.del-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
		padding-right: 28px;
	}
	:global(.del-desc) {
		font-size: 12.5px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}
	:global(.del-close) {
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
	:global(.del-close:hover) {
		background: var(--surface-2);
		color: var(--text);
	}
	.del-roles {
		display: flex;
		flex-wrap: wrap;
		gap: 6px;
	}
	.del-role {
		display: inline-flex;
		align-items: baseline;
		gap: 6px;
		font-family: var(--font-mono);
		font-size: 12px;
		border: 1px solid var(--border);
		background: var(--surface-2);
		border-radius: var(--r-pill, 999px);
		padding: 3px 10px;
		color: var(--text);
	}
	.del-role-members {
		color: var(--text-3);
	}
	.del-choices {
		border: none;
		padding: 0;
		margin: 0;
		display: flex;
		flex-direction: column;
		gap: 8px;
	}
	.del-legend {
		font-size: 12px;
		font-weight: 700;
		letter-spacing: 0.04em;
		text-transform: uppercase;
		color: var(--text-3);
		padding: 0;
		margin-bottom: 4px;
	}
	.del-choice {
		display: flex;
		align-items: flex-start;
		gap: 9px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		padding: 10px 12px;
		cursor: pointer;
		font-size: 13px;
		color: var(--text);
	}
	.del-choice:has(input:checked) {
		border-color: var(--accent);
		background: color-mix(in srgb, var(--accent-weak) 40%, var(--surface));
	}
	.del-choice input {
		margin-top: 3px;
		accent-color: var(--accent);
	}
	.del-choice-hint {
		display: block;
		font-size: 12px;
		color: var(--text-3);
		margin-top: 2px;
	}
	.del-foot {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
	}
	.del-cancel {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		border-radius: var(--r);
		padding: 8px 14px;
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text);
		cursor: pointer;
	}
	.del-cancel:hover:not(:disabled) {
		background: var(--surface-2);
	}
	.del-confirm {
		border: none;
		background: var(--accent);
		color: var(--on-accent);
		border-radius: var(--r);
		padding: 8px 16px;
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}
	.del-confirm:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}
	.del-confirm-danger {
		background: var(--danger);
		color: var(--on-danger, #fff);
	}
</style>
