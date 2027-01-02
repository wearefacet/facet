<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { ArrowLeft } from '@lucide/svelte';
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import AccountCreateForm, {
		type PersonAccountInput
	} from '$lib/components/features/admin/AccountCreateForm.svelte';
	import { createServiceAccount } from '$lib/iam/accountApiKeys.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Configure account create — `/Configure/access/accounts/new`.
	 *
	 * The custom create surface replaces the DVT form route for new accounts:
	 * the form creates a person account through the standard document
	 * collection and a service account through the operator endpoint. On
	 * success the page opens the new account's Configure detail page.
	 */

	let { data } = $props();

	const driver = $derived(data.driver);

	async function createPerson(input: PersonAccountInput): Promise<string> {
		const payload: Record<string, unknown> = { email: input.email, name: input.name };
		if (input.organizational_unit) payload.organizational_unit = input.organizational_unit;
		const created = await driver
			.domain('iam')
			.doctype<Record<string, unknown>>('Account')
			.create(payload);
		return created.meta.id;
	}

	async function handleCreated(id: string): Promise<void> {
		await goto(resolve('/Configure/access/accounts/[id]', { id }));
	}

	function handleCancel(): void {
		void goto(resolve('/Configure/access/accounts'));
	}
</script>

<svelte:head>
	<title>{m.configure_accounts_create_page_title()}</title>
</svelte:head>

<div class="page">
	<PageHeader
		title={m.configure_accounts_create_title()}
		subtitle={m.configure_accounts_create_subtitle()}
	>
		{#snippet actions()}
			<Button href={resolve('/Configure/access/accounts')} variant="secondary" size="sm">
				{#snippet iconLeft()}
					<ArrowLeft size={14} strokeWidth={2} aria-hidden="true" />
				{/snippet}
				{m.configure_accounts_back()}
			</Button>
		{/snippet}
	</PageHeader>

	<AccountCreateForm
		{createPerson}
		{createServiceAccount}
		oncreated={handleCreated}
		oncancel={handleCancel}
	/>
</div>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1400px;
		margin: 0 auto;
	}
</style>
