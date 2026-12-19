<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X } from '@lucide/svelte';
	import * as m from '$lib/paraglide/messages';

	/**
	 * NewTemplateDialog — create an `iam.RoleTemplate`.
	 *
	 * Two entry points share it:
	 *
	 * - The **templates page** ("+ New template"): name, label, description;
	 *   the rights are authored in the editor after creation.
	 * - The **roles editor** ("Save as template"): the same fields plus the
	 *   *and make this role follow it* option — confirming also writes
	 *   `template_refs` on the role, which turns it composed (§8.6).
	 *
	 * `name` follows the doctype identifier grammar
	 * (`^[a-z][a-z0-9_]*$`); it is unique and immutable. The host passes
	 * the template names it already knows (`existingNames`), so a
	 * duplicate warns inline; the backend re-validates and its structured
	 * details surface below the form.
	 */

	let {
		open = $bindable(false),
		allowFollow = false,
		fromRoleLabel = '',
		existingNames = [],
		oncreate
	}: {
		open?: boolean;
		/** Show the "make this role follow it" option (roles-editor entry). */
		allowFollow?: boolean;
		/** The role label the rights come from (roles-editor entry). */
		fromRoleLabel?: string;
		/**
		 * Template names the host already knows, for the inline duplicate
		 * hint. Advisory only: the host list can lag the server, so Create
		 * stays armed and the backend refusal stays the authority.
		 */
		existingNames?: string[];
		/**
		 * Called on confirm. Returns `null` on success (the dialog closes),
		 * a single error string, or a `{ message, details }` object so the
		 * structured `DataSourceError.details` render with full context.
		 */
		oncreate?: (
			name: string,
			label: string,
			description: string,
			follow: boolean
		) => Promise<string | { message: string; details: string[] } | null>;
	} = $props();

	let name = $state('');
	let label = $state('');
	let description = $state('');
	let follow = $state(false);
	let errorMessage = $state<string | undefined>(undefined);
	let errorDetails = $state<string[]>([]);
	let submitting = $state(false);

	function reset() {
		name = '';
		label = '';
		description = '';
		follow = false;
		errorMessage = undefined;
		errorDetails = [];
		submitting = false;
	}

	// Reset on open — same rule as NewRoleDialog: a programmatic close does
	// not fire Bits UI's onOpenChange, so reset at open time.
	$effect(() => {
		if (open) reset();
	});

	// iam.RoleTemplate.name pattern — same grammar as the role name.
	// Label and description gate Create; the editor refuses an empty
	// description too, and the docs name it required.
	const PATTERN = /^[a-z][a-z0-9_]*$/;
	const valid = $derived(
		PATTERN.test(name.trim()) && label.trim().length > 0 && description.trim().length > 0
	);

	// The pattern error wins: a name that fails the grammar cannot match a
	// known template (every stored name follows the grammar).
	const namePatternError = $derived(name.trim().length > 0 && !PATTERN.test(name.trim()));
	const nameDuplicate = $derived(
		!namePatternError && name.trim().length > 0 && existingNames.includes(name.trim())
	);

	async function handleSubmit() {
		const trimmedName = name.trim();
		if (!trimmedName || !valid || submitting) return;
		submitting = true;
		errorMessage = undefined;
		errorDetails = [];
		const err = await oncreate?.(trimmedName, label.trim(), description.trim(), follow);
		submitting = false;
		if (err) {
			if (typeof err === 'string') {
				errorMessage = err;
				errorDetails = [];
			} else {
				errorMessage = err.message;
				errorDetails = err.details;
			}
			return;
		}
		open = false;
	}
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="new-tpl-overlay" />
		<Dialog.Content class="new-tpl-content">
			<Dialog.Title class="new-tpl-title">{m.rbac_new_template()}</Dialog.Title>
			<Dialog.Description class="new-tpl-desc">
				{#if allowFollow}
					{m.rbac_new_template_desc_from_role({ role: fromRoleLabel })}
				{:else}
					{m.rbac_new_template_desc()}
				{/if}
			</Dialog.Description>

			<form
				class="new-tpl-form"
				onsubmit={(e) => {
					e.preventDefault();
					handleSubmit();
				}}
			>
				<div class="field">
					<label class="field-label" for="new-tpl-name">{m.common_name()}</label>
					<input
						id="new-tpl-name"
						class="text-input"
						class:invalid={namePatternError || nameDuplicate}
						bind:value={name}
						placeholder={m.rbac_new_template_name_placeholder()}
						autocomplete="off"
					/>
					{#if namePatternError}
						<p class="hint">{m.rbac_new_template_name_error()}</p>
					{:else if nameDuplicate}
						<p class="hint">{m.rbac_new_template_name_duplicate()}</p>
					{:else}
						<p class="hint">{m.rbac_new_template_name_helper()}</p>
					{/if}
				</div>

				<div class="field">
					<label class="field-label" for="new-tpl-label">
						{m.rbac_template_label()}
						<span class="field-optional">{m.rbac_new_template_required()}</span>
					</label>
					<input
						id="new-tpl-label"
						class="text-input"
						bind:value={label}
						placeholder={m.rbac_new_template_label_placeholder()}
						autocomplete="off"
					/>
				</div>

				<div class="field">
					<label class="field-label" for="new-tpl-desc">
						{m.common_description()}
						<span class="field-optional">{m.rbac_new_template_required()}</span>
					</label>
					<textarea
						id="new-tpl-desc"
						class="desc-input"
						bind:value={description}
						placeholder={m.rbac_new_template_desc_placeholder()}
						rows="3"></textarea>
				</div>

				{#if allowFollow}
					<label class="follow-check">
						<input type="checkbox" bind:checked={follow} />
						<span>{m.rbac_new_template_follow({ role: fromRoleLabel })}</span>
					</label>
				{/if}

				<div class="actions">
					<button class="cancel-btn" type="button" onclick={() => (open = false)}
						>{m.common_cancel()}</button
					>
					<button class="create-btn" type="submit" disabled={!valid || submitting}>
						{submitting ? m.common_creating() : m.rbac_create_template_button()}
					</button>
				</div>
			</form>

			{#if errorMessage}
				<div class="err" role="alert">
					<p class="err-head">{errorMessage}</p>
					{#if errorDetails.length > 0}
						<ul class="err-details">
							{#each errorDetails as d, index (index)}
								<li>{d}</li>
							{/each}
						</ul>
					{/if}
				</div>
			{/if}

			<Dialog.Close class="close-btn" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.new-tpl-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(0, 0, 0, 0.45);
		z-index: 100;
	}
	:global(.new-tpl-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(500px, 90vw);
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg, 12px);
		box-shadow: 0 12px 40px rgba(0, 0, 0, 0.25);
		z-index: 101;
		padding: 24px;
		gap: 16px;
	}
	:global(.new-tpl-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
	}
	:global(.new-tpl-desc) {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}
	.new-tpl-form {
		display: flex;
		flex-direction: column;
		gap: 16px;
	}
	.field {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}
	.field-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
	}
	.field-optional {
		font-weight: 400;
		color: var(--text-3);
	}
	.text-input,
	.desc-input {
		width: 100%;
		padding: 9px 11px;
		border: 1px solid var(--border-strong, var(--border));
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-size: 13.5px;
	}
	.text-input {
		font-family: var(--font-mono);
	}
	.desc-input {
		font-family: var(--font-sans);
		resize: vertical;
		min-height: 64px;
		line-height: 1.45;
	}
	.text-input:focus-visible,
	.desc-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}
	.text-input.invalid {
		border-color: var(--danger);
	}
	.hint {
		font-size: 11.5px;
		color: var(--text-3);
		margin: 0;
	}
	.follow-check {
		display: flex;
		align-items: center;
		gap: 8px;
		font-size: 13px;
		color: var(--text);
		cursor: pointer;
	}
	.follow-check input {
		accent-color: var(--accent);
	}
	.actions {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
		margin-top: 4px;
	}
	.cancel-btn,
	.create-btn {
		padding: 6px 14px;
		border-radius: var(--r);
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}
	.cancel-btn {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		color: var(--text);
	}
	.cancel-btn:hover {
		background: var(--sunken, var(--surface));
	}
	.create-btn {
		border: 1px solid var(--accent);
		background: var(--accent);
		/* `--on-accent` (dark) sits on the gold fill; `--accent-ink` is
		   gold-on-light and unreadable on a gold fill. */
		color: var(--on-accent);
	}
	.create-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}
	.err {
		display: flex;
		flex-direction: column;
		gap: 6px;
		font-size: 13px;
		color: var(--danger);
		margin: 0;
		padding: 8px 10px;
		background: var(--danger-weak, rgba(220, 38, 38, 0.08));
		border-radius: var(--r);
	}
	.err-head {
		margin: 0;
		font-weight: 600;
	}
	.err-details {
		margin: 0;
		padding-left: 16px;
	}
	.err-details li {
		font-family: var(--font-mono);
		font-size: 12px;
		line-height: 1.5;
	}
	:global(.new-tpl-content .close-btn) {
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
	:global(.new-tpl-content .close-btn:hover) {
		background: var(--sunken);
		color: var(--text);
	}
</style>
