<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import PackageDetailView from '$lib/components/features/configure/PackageDetailView.svelte';
	import InstallPackageDialog from '$lib/components/features/configure/InstallPackageDialog.svelte';
	import UpgradePackageDialog from '$lib/components/features/configure/UpgradePackageDialog.svelte';
	import {
		fetchCatalog,
		type CatalogEntry,
		type CatalogResponse,
		type RegistrySource
	} from '$lib/packages/packagesClient.js';
	import { apiFetch } from '$lib/session.svelte.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Package detail — `/Configure/packages/[name]`. The route owns the
	 * catalog load (the entry plus the same-catalog publisher count) and
	 * the not-found state; the view renders the entry and emits the
	 * install/update/tag/more actions back here, where the dialogs and the
	 * navigation live. A completed job re-fetches the catalog so the
	 * installed state on the version card refreshes in place.
	 */
	let { params }: { params: { name: string } } = $props();

	const name = $derived(params.name);

	let catalog = $state<CatalogResponse | null>(null);
	let catalogFailed = $state(false);
	let loading = $state(true);
	/** Bumped by every completed job — the catalog reloads. */
	let refreshSignal = $state(0);
	let loadGeneration = 0;
	let lastName = '';

	$effect(() => {
		void refreshSignal;
		if (name !== lastName) {
			lastName = name;
			loading = true;
		}
		const gen = ++loadGeneration;
		fetchCatalog(apiFetch as unknown as (input: string) => Promise<Response>)
			.then((body) => {
				if (gen !== loadGeneration) return;
				catalog = body;
				catalogFailed = false;
			})
			.catch(() => {
				if (gen !== loadGeneration) return;
				catalog = null;
				catalogFailed = true;
			})
			.finally(() => {
				if (gen === loadGeneration) loading = false;
			});
	});

	const entry = $derived<CatalogEntry | null>(
		catalog?.packages.find((p) => p.name === name) ?? null
	);

	/** Catalog packages sharing the entry's publisher — the vendor card's meta. */
	const publisherCount = $derived(
		entry && catalog ? catalog.packages.filter((p) => p.publisher === entry.publisher).length : 0
	);

	// ── Actions ────────────────────────────────────────────────────────

	let installOpen = $state(false);
	let installSource = $state<RegistrySource | null>(null);
	let upgradeOpen = $state(false);
	let upgradeSource = $state<RegistrySource | null>(null);

	function openInstall(pkgName: string, version: string) {
		installSource = { name: pkgName, version };
		installOpen = true;
	}

	function openUpdate(pkgName: string, version: string) {
		upgradeSource = { name: pkgName, version };
		upgradeOpen = true;
	}

	function jobLanded() {
		refreshSignal += 1;
	}

	function goBack() {
		goto(resolve('/Configure/packages'));
	}

	function goTag(tag: string) {
		goto(resolve(`/Configure/packages?tag=${encodeURIComponent(tag)}`));
	}

	function goMore(publisher: string) {
		goto(resolve(`/Configure/packages?q=${encodeURIComponent(publisher)}`));
	}
</script>

<svelte:head>
	<title>
		{entry
			? m.configure_packages_detail_page_title({ name: entry.title || entry.name })
			: m.configure_packages_page_title()}
	</title>
</svelte:head>

<div class="page">
	<PageHeader title={entry?.title || name} subtitle={m.configure_packages_subtitle()}>
		{#snippet actions()}
			<span class="crumb" aria-hidden="true">{name}</span>
		{/snippet}
	</PageHeader>

	{#if loading}
		<p class="note" role="status">{m.configure_packages_loading()}</p>
	{:else if catalogFailed}
		<p class="note" role="alert">{m.configure_packages_catalog_unavailable()}</p>
	{:else if !entry}
		<div class="missing">
			<p class="note" role="alert">{m.configure_packages_detail_not_found()}</p>
			<button type="button" class="back-link" onclick={goBack}>
				{m.configure_packages_back()}
			</button>
		</div>
	{:else}
		<PackageDetailView
			{entry}
			{publisherCount}
			onback={goBack}
			oninstall={openInstall}
			onupdate={openUpdate}
			ontag={goTag}
			onmore={goMore}
		/>

		<InstallPackageDialog bind:open={installOpen} source={installSource} oninstalled={jobLanded} />
		<UpgradePackageDialog
			bind:open={upgradeOpen}
			packageName={entry.name}
			source={upgradeSource}
			onchanged={jobLanded}
		/>
	{/if}
</div>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1400px;
		margin: 0 auto;
		display: flex;
		flex-direction: column;
		gap: 26px;
	}

	.note {
		font-size: 13px;
		color: var(--text-2);
		margin: 0;
	}

	.missing {
		display: flex;
		flex-direction: column;
		gap: 10px;
		align-items: flex-start;
	}

	.back-link {
		background: none;
		border: 0;
		padding: 4px 0;
		color: var(--accent-ink);
		font: inherit;
		font-size: 13px;
		cursor: pointer;
	}

	.back-link:hover {
		text-decoration: underline;
	}

	.back-link:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
		border-radius: 4px;
	}

	.crumb {
		font-family: var(--font-mono);
		font-size: 12px;
		color: var(--text-3);
	}
</style>
