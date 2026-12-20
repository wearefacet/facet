<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Dialog } from 'bits-ui';
	import { X, ShieldAlert } from '@lucide/svelte';
	import Input from '../../primitives/forms/Input.svelte';
	import Button from '../../primitives/actions/Button.svelte';
	import * as m from '$lib/paraglide/messages';
	import type { MfaConfirmation } from '$lib/auth.svelte';

	/**
	 * MfaResetDialog — confirmation gate for the admin MFA disable route
	 * (`POST /Api/iam/mfa/disable`). The route needs a plain browser session
	 * and a recent confirmation of the caller's own identity: the caller's
	 * password or a code from the caller's active MFA enrollment (TOTP or a
	 * single-use backup code). The target account is the account being reset.
	 */

	let {
		/** Two-way bindable open state. */
		open = $bindable(false),
		loading = false,
		error,
		onconfirm
	}: {
		open?: boolean;
		loading?: boolean;
		/** Backend refusal shown inside the dialog (missing/wrong confirmation). */
		error?: string;
		onconfirm?: (confirmation: MfaConfirmation) => void;
	} = $props();

	let mode = $state<'password' | 'mfa_code'>('password');
	let secret = $state('');

	// Start every open from a clean password prompt.
	$effect(() => {
		if (open) {
			mode = 'password';
			secret = '';
		}
	});

	// A mode flip clears the previous input so a password never rides as an
	// MFA code (or the reverse).
	$effect(() => {
		void mode;
		secret = '';
	});

	function handleSubmit(e: SubmitEvent) {
		e.preventDefault();
		const value = mode === 'mfa_code' ? secret.trim() : secret;
		if (!value) return;
		onconfirm?.(mode === 'password' ? { kind: 'password', value } : { kind: 'mfa_code', value });
	}
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="mfa-reset-overlay" />
		<Dialog.Content class="mfa-reset-content">
			<Dialog.Title class="mfa-reset-title">{m.admin_reset_mfa_confirm_title()}</Dialog.Title>
			<Dialog.Description class="mfa-reset-desc">
				{m.admin_reset_mfa_confirm_body()}
			</Dialog.Description>
			<Dialog.Close
				class="mfa-reset-close"
				title={m.common_close()}
				aria-label={m.common_close()}
				disabled={loading}
			>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>

			{#if error}
				<div class="mfa-reset-error" role="alert">
					<ShieldAlert size={15} stroke-width={1.8} aria-hidden="true" />
					<span>{error}</span>
				</div>
			{/if}

			<form class="mfa-reset-form" onsubmit={handleSubmit}>
				<p class="mfa-reset-identity">{m.admin_reset_mfa_confirm_identity()}</p>

				<fieldset class="mfa-reset-modes">
					<legend class="mfa-reset-legend">{m.admin_reset_mfa_confirm_mode_legend()}</legend>
					<label class="mfa-reset-mode">
						<input
							type="radio"
							name="mfa-reset-mode"
							value="password"
							bind:group={mode}
							disabled={loading}
						/>
						<span>{m.admin_reset_mfa_confirm_password()}</span>
					</label>
					<label class="mfa-reset-mode">
						<input
							type="radio"
							name="mfa-reset-mode"
							value="mfa_code"
							bind:group={mode}
							disabled={loading}
						/>
						<span>{m.admin_reset_mfa_confirm_mfa_code()}</span>
					</label>
				</fieldset>

				{#if mode === 'password'}
					<Input
						label={m.admin_reset_mfa_confirm_password_label()}
						type="password"
						placeholder="••••••••"
						bind:value={secret}
						required
						autocomplete="current-password"
						disabled={loading}
					/>
				{:else}
					<Input
						label={m.admin_reset_mfa_confirm_mfa_label()}
						type="text"
						placeholder={m.admin_reset_mfa_confirm_mfa_placeholder()}
						bind:value={secret}
						required
						autocomplete="one-time-code"
						disabled={loading}
					/>
				{/if}

				<footer class="mfa-reset-actions">
					<Button variant="secondary" size="sm" disabled={loading} onclick={() => (open = false)}>
						{m.common_cancel()}
					</Button>
					<Button type="submit" variant="danger" size="sm" {loading} disabled={!secret}>
						{m.admin_reset_mfa()}
					</Button>
				</footer>
			</form>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.mfa-reset-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(0, 0, 0, 0.45);
		z-index: 110;
	}

	:global(.mfa-reset-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(440px, 92vw);
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		box-shadow: var(--sh-2);
		z-index: 111;
		padding: 22px;
		gap: 12px;
	}

	:global(.mfa-reset-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
		padding-right: 28px;
	}

	:global(.mfa-reset-desc) {
		font-size: 12.5px;
		color: var(--text-2);
		margin: 0;
		line-height: 1.45;
	}

	:global(.mfa-reset-close) {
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

	:global(.mfa-reset-close:hover:not(:disabled)) {
		background: var(--sunken);
		color: var(--text);
	}

	:global(.mfa-reset-close:focus-visible) {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	.mfa-reset-error {
		display: flex;
		align-items: flex-start;
		gap: 8px;
		padding: 9px 11px;
		border-radius: var(--r);
		background: var(--danger-weak);
		color: var(--danger);
		font-size: 12.5px;
		line-height: 1.45;
		border: 1px solid color-mix(in srgb, var(--danger) 30%, transparent);
	}

	.mfa-reset-error :global(svg) {
		flex: none;
		margin-top: 2px;
	}

	.mfa-reset-form {
		display: flex;
		flex-direction: column;
		gap: 12px;
	}

	.mfa-reset-identity {
		margin: 0;
		font-size: 12.5px;
		color: var(--text-2);
		line-height: 1.45;
	}

	.mfa-reset-modes {
		border: none;
		padding: 0;
		margin: 0;
		display: flex;
		align-items: center;
		gap: 14px;
		flex-wrap: wrap;
	}

	.mfa-reset-legend {
		font-size: 11px;
		font-weight: 600;
		text-transform: uppercase;
		letter-spacing: 0.05em;
		color: var(--text-3);
		padding: 0;
		width: 100%;
		margin-bottom: 2px;
	}

	.mfa-reset-mode {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		font-size: 12.5px;
		color: var(--text);
		cursor: pointer;
	}

	.mfa-reset-mode input {
		accent-color: var(--accent);
	}

	.mfa-reset-actions {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
		margin-top: 2px;
	}
</style>
