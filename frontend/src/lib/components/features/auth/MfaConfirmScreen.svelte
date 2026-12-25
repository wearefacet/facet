<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<!--
	MfaConfirmScreen — full-screen recent-confirmation prompt for MFA setup.

	The MFA management routes require a recent confirmation (current password or
	current MFA code) alongside the browser session, but a session minted
	within `MFA_FRESH_SESSION_WINDOW_S` is itself a recent authentication. The
	`preferred`-mode enrollment prompt right after a login therefore skips this
	screen; it stays as the fallback for a session past the fresh window. The
	account is not enrolled yet, so the current password is the only valid
	confirmation. The caller keeps the entered password and sends the same
	confirmation with both the setup and the verify request.
-->
<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { ShieldCheck, ArrowLeft, ArrowRight } from '@lucide/svelte';
	import Input from '../../primitives/forms/Input.svelte';
	import Button from '../../primitives/actions/Button.svelte';
	import AuthShell from './AuthShell.svelte';

	let {
		product = 'Facet',
		loading = false,
		error,
		cancelLabel = m.auth_back_signin(),
		cancelArrow = 'left',
		onsubmit,
		onCancel
	}: {
		product?: string;
		loading?: boolean;
		error?: string;
		cancelLabel?: string;
		cancelArrow?: 'left' | 'right';
		onsubmit?: (password: string) => void;
		onCancel?: () => void;
	} = $props();

	let password = $state('');

	function handleSubmit(e: SubmitEvent) {
		e.preventDefault();
		if (!password) return;
		onsubmit?.(password);
	}
</script>

<AuthShell
	maxWidth={420}
	gap={20}
	{error}
	title={m.auth_mfa_confirm_title()}
	sub={m.auth_mfa_confirm_sub({ product })}
>
	{#snippet icon()}
		<ShieldCheck size={22} />
	{/snippet}

	{#snippet footer()}
		{#if onCancel}
			<button class="link-btn" type="button" onclick={onCancel} data-testid="mfa-confirm-cancel">
				{#if cancelArrow === 'right'}
					{cancelLabel}
					<ArrowRight size={13} />
				{:else}
					<ArrowLeft size={13} />
					{cancelLabel}
				{/if}
			</button>
		{/if}
	{/snippet}

	<form class="confirm-form" onsubmit={handleSubmit}>
		<Input
			label={m.auth_current_password_label()}
			type="password"
			placeholder="••••••••"
			bind:value={password}
			required
			autocomplete="current-password"
			disabled={loading}
		/>

		<Button type="submit" variant="primary" size="lg" disabled={!password} {loading}>
			{m.auth_mfa_confirm_button()}
		</Button>
	</form>
</AuthShell>

<style>
	.confirm-form {
		display: flex;
		flex-direction: column;
		gap: 14px;
	}

	.confirm-form :global(.btn) {
		width: 100%;
	}
</style>
