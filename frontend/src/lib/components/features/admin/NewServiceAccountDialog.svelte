<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X } from '@lucide/svelte';
	import { roleDocIdToName, humanizeRoleName } from '$lib/authorization/roleMembership.js';
	import { apiFetch } from '$lib/session.svelte';
	import { apiErrorMessage } from '$lib/http.js';
	import { errorMessage } from '$lib/datasource/bannerError.js';
	import { createServiceAccount } from '$lib/iam/accountApiKeys.js';
	import { resetOnOpen } from '$lib/utils/resetOnOpen.svelte.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * New service account dialog — creates an `iam.Account` machine identity
	 * with at least one role. The role list is loaded from the readable
	 * `iam.Roles` documents (or injected) and the backend checks the caller's
	 * authority over every selected role.
	 */

	let {
		/** Two-way bindable open state. */
		open = $bindable(false),
		/** Role document ids offered in the picker. When omitted, `loadRoles` runs on open. */
		roles = undefined as string[] | undefined,
		/** Role loader — defaults to the readable `iam.Roles` documents. */
		loadRoles = loadAssignableRoles,
		/** Creator call — defaults to the real service-account endpoint. */
		createAccount = createServiceAccount,
		/** Called with the new account id after a successful create. */
		oncreated
	}: {
		open?: boolean;
		roles?: string[];
		loadRoles?: () => Promise<string[]>;
		createAccount?: typeof createServiceAccount;
		oncreated?: (id: string) => void | Promise<void>;
	} = $props();

	// Mirrors the account name limit used by the API key form.
	const NAME_MAX_LENGTH = 100;

	let name = $state('');
	let selectedRoles = $state<string[]>([]);
	let submitError = $state<string | undefined>(undefined);
	let submitting = $state(false);

	let loadedRoles = $state<string[] | null>(null);
	let rolesLoading = $state(false);
	let rolesLoadError = $state<string | undefined>(undefined);
	let roleLoadSeq = 0;

	function dedupeRoles(ids: string[]): string[] {
		return [...new Set(ids.filter((id): id is string => typeof id === 'string' && id.length > 0))];
	}

	const availableRoles = $derived(
		roles !== undefined ? dedupeRoles(roles) : dedupeRoles(loadedRoles ?? [])
	);

	async function loadAssignableRoles(): Promise<string[]> {
		const res = await apiFetch('/Api/iam/Roles?items=500');
		if (!res.ok) throw await apiErrorMessage(res, m.service_account_new_roles_error());
		const body = (await res.json()) as {
			data?: Array<{ meta?: { id?: unknown } }>;
		};
		return (body.data ?? [])
			.map((row) => row.meta?.id)
			.filter((id): id is string => typeof id === 'string');
	}

	async function refreshRoles() {
		if (roles !== undefined) return;
		const seq = ++roleLoadSeq;
		rolesLoading = true;
		rolesLoadError = undefined;
		try {
			const next = await loadRoles();
			if (seq === roleLoadSeq) loadedRoles = dedupeRoles(next);
		} catch (e) {
			if (seq === roleLoadSeq) {
				loadedRoles = [];
				rolesLoadError = errorMessage(e, m.service_account_new_roles_error());
			}
		} finally {
			if (seq === roleLoadSeq) rolesLoading = false;
		}
	}

	function reset() {
		name = '';
		selectedRoles = [];
		submitError = undefined;
		submitting = false;
		rolesLoadError = undefined;
		if (roles === undefined) {
			loadedRoles = null;
			void refreshRoles();
		}
	}

	// Reset on every open edge — covers programmatic closes too.
	resetOnOpen(() => open, reset);

	const valid = $derived(name.trim().length > 0 && selectedRoles.length > 0);

	async function handleSubmit() {
		if (!valid || submitting) return;
		submitting = true;
		submitError = undefined;
		try {
			const created = await createAccount({ name: name.trim(), roles: [...selectedRoles] });
			open = false;
			await oncreated?.(created.id);
		} catch (e) {
			submitError = errorMessage(e, m.service_account_new_error());
		} finally {
			submitting = false;
		}
	}
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="new-sa-overlay" />
		<Dialog.Content class="new-sa-content">
			<Dialog.Title class="new-sa-title">{m.service_account_new_title()}</Dialog.Title>
			<Dialog.Description class="new-sa-desc">
				{m.service_account_new_helper()}
			</Dialog.Description>

			<form
				class="new-sa-form"
				onsubmit={(e) => {
					e.preventDefault();
					handleSubmit();
				}}
			>
				<div class="field">
					<label class="field-label" for="new-service-account-name">{m.common_name()}</label>
					<input
						id="new-service-account-name"
						class="name-input"
						maxlength={NAME_MAX_LENGTH}
						bind:value={name}
						placeholder={m.service_account_new_name_placeholder()}
						autocomplete="off"
					/>
					<p class="hint">{m.service_account_new_name_helper({ max: NAME_MAX_LENGTH })}</p>
				</div>

				<fieldset class="field field-set">
					<legend class="field-label">{m.service_account_new_roles_label()}</legend>
					{#if rolesLoading}
						<p class="hint">{m.service_account_new_roles_loading()}</p>
					{:else if rolesLoadError}
						<p class="hint hint-error" role="alert">{rolesLoadError}</p>
					{:else if availableRoles.length === 0}
						<p class="hint">{m.service_account_new_roles_empty()}</p>
					{:else}
						<div class="role-list">
							{#each availableRoles as roleId (roleId)}
								<label class="role-option">
									<input type="checkbox" value={roleId} bind:group={selectedRoles} />
									<span>{humanizeRoleName(roleDocIdToName(roleId))}</span>
								</label>
							{/each}
						</div>
					{/if}
					<p class="hint">{m.service_account_new_roles_helper()}</p>
				</fieldset>

				<div class="actions">
					<button class="cancel-btn" type="button" onclick={() => (open = false)}
						>{m.common_cancel()}</button
					>
					<button class="create-btn" type="submit" disabled={!valid || submitting}>
						{submitting ? m.common_creating() : m.service_account_new_submit()}
					</button>
				</div>
			</form>

			{#if submitError}
				<div class="err" role="alert">
					<p class="err-head">{submitError}</p>
				</div>
			{/if}

			<Dialog.Close class="close-btn" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.new-sa-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(0, 0, 0, 0.45);
		z-index: 100;
	}

	:global(.new-sa-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(480px, 90vw);
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		box-shadow: 0 12px 40px rgba(0, 0, 0, 0.25);
		z-index: 101;
		padding: 24px;
		gap: 16px;
	}

	:global(.new-sa-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
	}

	:global(.new-sa-desc) {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}

	.new-sa-form {
		display: flex;
		flex-direction: column;
		gap: 16px;
	}

	.field {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.field-set {
		border: none;
		margin: 0;
		padding: 0;
		min-width: 0;
	}

	.field-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
		padding: 0;
	}

	.name-input {
		width: 100%;
		padding: 9px 11px;
		border: 1px solid var(--border-strong);
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-size: 13.5px;
		font-family: var(--font-mono);
	}

	.name-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}

	.hint {
		font-size: 11.5px;
		color: var(--text-3);
		margin: 0;
	}

	.hint-error {
		color: var(--danger);
	}

	.role-list {
		display: flex;
		flex-direction: column;
		gap: 6px;
		max-height: 200px;
		overflow-y: auto;
		padding: 8px 10px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
	}

	.role-option {
		display: flex;
		align-items: center;
		gap: 8px;
		font-size: 13px;
		color: var(--text);
		cursor: pointer;
	}

	.role-option input {
		accent-color: var(--accent);
		cursor: pointer;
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
		border: 1px solid var(--border-strong);
		background: var(--surface);
		color: var(--text);
	}

	.cancel-btn:hover {
		background: var(--sunken);
	}

	.create-btn {
		border: 1px solid var(--accent);
		background: var(--accent);
		/* Gold fill carries dark text — `--accent-ink` is gold-on-light and
		   invisible on a gold fill (see tokens: "Gold fill ≠ gold text"). */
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
		background: var(--danger-weak);
		border-radius: var(--r);
	}

	.err-head {
		margin: 0;
		font-weight: 600;
	}

	:global(.new-sa-content .close-btn) {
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

	:global(.new-sa-content .close-btn:hover) {
		background: var(--sunken);
		color: var(--text);
	}

	:global(.new-sa-content .close-btn:focus-visible) {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}
</style>
