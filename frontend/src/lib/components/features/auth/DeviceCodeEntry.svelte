<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<!--
	DeviceCodeEntry — step 1 of the device approval flow.

	One input, auto-formatted to the RFC 8628 device-code shape
	(XXXX-XXXX, vowel-free alphabet). The lookup call stays with the page:
	this screen checks the code shape, emits the normalized code, and
	renders the lookup outcome as an inline message.
-->
<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { AppWindow, Keyboard } from '@lucide/svelte';
	import Button from '../../primitives/actions/Button.svelte';
	import AuthShell from './AuthShell.svelte';
	import { formatDeviceCode, normalizeDeviceCode, sanitizeDeviceCodeInput } from './deviceCode';

	let {
		product = 'Facet',
		initialCode = '',
		error = null,
		loading = false,
		onsubmit
	}: {
		product?: string;
		/** Raw `user_code` from the page URL — pre-fills the input. */
		initialCode?: string;
		/** Inline message under the input: the lookup outcome, or the shape check. */
		error?: string | null;
		loading?: boolean;
		/** Emits the normalized code when the user continues. */
		onsubmit?: (code: string) => void;
	} = $props();

	// Display value, always the canonical dashed uppercase form. A plain input
	// with a forced DOM write — see doc/frontend/workflow.md → `bind:value`
	// vs. `oninput` sanitization: a binding would keep the raw typed character
	// visible and make the character filter impossible.
	// svelte-ignore state_referenced_locally -- the pre-fill is a mount-time seed:
	// the page remounts this screen on every step change, and a later prop change
	// must not reformat over the user's typing.
	let value = $state(formatDeviceCode(sanitizeDeviceCodeInput(initialCode)));
	// Client-side shape error. The lookup outcome arrives through `error`.
	let fieldError = $state<string | null>(null);

	const shownError = $derived(error ?? fieldError);

	function handleInput(e: Event) {
		const target = e.target as HTMLInputElement;
		value = formatDeviceCode(sanitizeDeviceCodeInput(target.value));
		target.value = value;
	}

	function handleSubmit(e: SubmitEvent) {
		e.preventDefault();
		if (loading) return;
		const code = normalizeDeviceCode(value);
		if (!code) {
			fieldError = m.apps_device_code_invalid();
			return;
		}
		fieldError = null;
		onsubmit?.(code);
	}
</script>

<AuthShell maxWidth={460} gap={18} subMaxWidth={360}>
	{#snippet icon()}
		<Keyboard size={22} />
	{/snippet}

	{#snippet title()}
		{m.apps_device_enter_title()}
	{/snippet}

	{#snippet sub()}
		{m.apps_device_enter_sub()}
	{/snippet}

	{#snippet footer()}
		<footer class="device-foot">
			<AppWindow size={12} aria-hidden="true" />
			<span>{m.apps_footer({ product })}</span>
		</footer>
	{/snippet}

	<form class="device-form" onsubmit={handleSubmit}>
		<label class="device-code-label" for="device-code-input">{m.apps_device_code_label()}</label>
		<input
			id="device-code-input"
			class="device-code-input"
			class:device-code-input-error={Boolean(shownError)}
			type="text"
			{value}
			maxlength={9}
			placeholder={m.apps_device_code_placeholder()}
			autocomplete="off"
			autocapitalize="characters"
			spellcheck="false"
			disabled={loading}
			aria-invalid={shownError ? 'true' : undefined}
			aria-describedby={shownError ? 'device-code-error' : undefined}
			oninput={handleInput}
		/>
		{#if shownError}
			<p id="device-code-error" class="device-msg" role="alert">{shownError}</p>
		{:else if loading}
			<p class="device-msg device-msg-status" role="status">{m.apps_device_checking()}</p>
		{/if}
		<div class="device-actions">
			<Button type="submit" variant="primary" size="lg" disabled={loading} {loading}>
				{m.apps_device_continue()}
			</Button>
		</div>
	</form>
</AuthShell>

<style>
	.device-form {
		display: flex;
		flex-direction: column;
		gap: 6px;
		margin: 0;
	}

	.device-code-label {
		font-size: 12.5px;
		font-weight: 600;
		color: var(--text);
	}

	.device-code-input {
		font-family: var(--font-mono);
		font-size: 20px;
		letter-spacing: 0.18em;
		text-align: center;
		text-transform: uppercase;
		width: 100%;
		box-sizing: border-box;
		padding: 10px 12px;
		color: var(--text);
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r);
		outline: none;
		transition:
			border-color 0.12s,
			box-shadow 0.12s;
	}

	.device-code-input:focus {
		border-color: var(--accent);
		box-shadow: 0 0 0 3px var(--accent-weak);
	}

	.device-code-input:disabled {
		opacity: 0.5;
		cursor: not-allowed;
		background: var(--surface-2);
	}

	.device-code-input::placeholder {
		color: var(--text-3);
		font-size: 13px;
		letter-spacing: 0.08em;
	}

	.device-code-input-error {
		border-color: var(--danger);
	}

	.device-code-input-error:focus {
		box-shadow: 0 0 0 3px var(--danger-weak);
	}

	.device-msg {
		margin: 0;
		font-size: 12px;
		color: var(--danger);
		line-height: 1.45;
	}

	.device-msg-status {
		color: var(--text-2);
	}

	.device-actions {
		display: flex;
		margin-top: 10px;
	}

	.device-actions :global(.btn) {
		flex: 1;
	}

	.device-foot {
		display: flex;
		align-items: center;
		justify-content: center;
		gap: 6px;
		padding-top: 10px;
		border-top: 1px solid var(--border);
		font-size: 11px;
		color: var(--text-3);
		font-family: var(--font-mono);
	}

	.device-foot :global(svg) {
		color: var(--text-3);
	}
</style>
