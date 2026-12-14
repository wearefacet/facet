<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<!--
	DeviceApprovalScreen — the presentational surface of the device
	approval flow (RFC 8628 user-agent steps).

	The page owns the step machine and the API calls; this component renders
	the step it is told to: code entry, the consent view (through
	ConsentScreen, with the requester warning and the device labels), or the
	terminal result. There is no redirect disclosure — a device flow never
	returns the browser anywhere.
-->
<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { CheckCircle2, ShieldX } from '@lucide/svelte';
	import AuthShell from './AuthShell.svelte';
	import ConsentScreen from './ConsentScreen.svelte';
	import DeviceCodeEntry from './DeviceCodeEntry.svelte';
	import type { ConsentScreen as ConsentScreenData } from './oauthTypes';

	let {
		product = 'Facet',
		step = 'enter',
		initialCode = '',
		error = null,
		loading = false,
		consent = null,
		warning = null,
		onsubmit,
		onapprove,
		ondeny
	}: {
		product?: string;
		/** Which surface to render. The page owns the transitions. */
		step?: 'enter' | 'consent' | 'approved' | 'denied';
		/** Raw `user_code` from the page URL — pre-fills the code entry. */
		initialCode?: string;
		/** Inline message for the code-entry step (lookup outcome). */
		error?: string | null;
		loading?: boolean;
		/** Consent payload the page mapped from the lookup response. */
		consent?: ConsentScreenData | null;
		/** Requester disclosure shown above the role election. */
		warning?: string | null;
		/** Emits the normalized code when the user continues. */
		onsubmit?: (code: string) => void;
		/** Emits the elected role when the user approves. */
		onapprove?: (choice: { role_id: string }) => void;
		/** Emits when the user denies. */
		ondeny?: () => void;
	} = $props();
</script>

{#if step === 'enter'}
	<DeviceCodeEntry {product} {initialCode} {error} {loading} {onsubmit} />
{:else if step === 'consent' && consent}
	<ConsentScreen
		{product}
		{consent}
		{loading}
		warning={warning ?? undefined}
		redirectUri={null}
		approveLabel={m.apps_device_approve()}
		denyLabel={m.apps_device_deny()}
		onconsent={onapprove}
		oncancel={ondeny}
	/>
{:else if step === 'approved'}
	<AuthShell maxWidth={460} gap={18} subMaxWidth={360}>
		{#snippet icon()}
			<CheckCircle2 size={22} />
		{/snippet}

		{#snippet title()}
			{m.apps_device_approved_title()}
		{/snippet}

		{#snippet sub()}
			{m.apps_device_approved_sub()}
		{/snippet}
	</AuthShell>
{:else if step === 'denied'}
	<AuthShell maxWidth={460} gap={18} subMaxWidth={360} iconTint="warn">
		{#snippet icon()}
			<ShieldX size={22} />
		{/snippet}

		{#snippet title()}
			{m.apps_device_denied_title()}
		{/snippet}

		{#snippet sub()}
			{m.apps_device_denied_sub()}
		{/snippet}
	</AuthShell>
{/if}
