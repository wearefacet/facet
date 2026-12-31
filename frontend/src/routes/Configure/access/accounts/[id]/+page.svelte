<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { invalidateAll } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import AccountDetail from '$lib/components/features/admin/AccountDetail.svelte';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Configure account detail — `/Configure/access/accounts/{id}`.
	 *
	 * Renders the bespoke `AccountDetail` surface inside the Configure shell,
	 * so opening an account from the admin listing keeps the Configure menu.
	 * The edit form returns here after a save (`?from=`).
	 */

	let { data } = $props();

	const backHref = resolve('/Configure/access/accounts');
	const editHref = $derived(
		`/iam/Account/${encodeURIComponent(data.doc.meta.id)}/edit?from=${encodeURIComponent(page.url.pathname)}`
	);
	const title = $derived(
		m.account_detail_page_title({ name: data.doc.meta.display_name ?? data.doc.meta.id })
	);
</script>

<svelte:head>
	<title>{title}</title>
</svelte:head>

<AccountDetail
	driver={data.driver}
	def={data.def}
	doc={data.doc}
	{backHref}
	{editHref}
	onchanged={() => invalidateAll()}
/>
