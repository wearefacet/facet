<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { Plus } from '@lucide/svelte';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import PackageBrowser from '$lib/components/features/configure/PackageBrowser.svelte';
	import InstallPackageDialog from '$lib/components/features/configure/InstallPackageDialog.svelte';
	import UpgradePackageDialog from '$lib/components/features/configure/UpgradePackageDialog.svelte';
	import UninstallPackageDialog from '$lib/components/features/configure/UninstallPackageDialog.svelte';
	import {
		fetchCatalog,
		latestVersion,
		versionNewerThan,
		type CatalogResponse,
		type RegistrySource
	} from '$lib/packages/packagesClient.js';
	import { loadInstalledPackages, type InstalledRow } from '$lib/packages/installed.js';
	import { apiFetch } from '$lib/session.svelte.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Marketplace — the admin surface over marketplace packages, rebuilt to
	 * the marketplace design: a tabbed browser (Browse / Installed /
	 * Updates) with search, tag chips, and the verified filter over the
	 * catalog cards, and the three dialogs behind it — install (upload or
	 * registry source), upgrade (upload or registry source, with the
	 * drift/partial review), uninstall. The card grid and the rows open the
	 * package's detail page (`/Configure/packages/[name]`), which owns the
	 * per-release install/update actions.
	 */
	let { data } = $props();

	const driver = $derived(data.driver);

	// ── Installed packages ─────────────────────────────────────────────

	let installed = $state<InstalledRow[]>([]);
	let installedError = $state(false);
	let loadingInstalled = $state(true);
	/** Bumped by every completed job — the list reloads. */
	let refreshSignal = $state(0);

	// ── Catalog ────────────────────────────────────────────────────────

	let catalog = $state<CatalogResponse | null>(null);
	let catalogFailed = $state(false);
	let catalogLoading = $state(true);

	let loadGeneration = 0;

	$effect(() => {
		// The signal read re-runs the whole load after a job lands; both
		// writes land after the awaits, so the effect does not re-run on its
		// own results.
		void refreshSignal;
		const gen = ++loadGeneration;

		const installedPromise = loadInstalledPackages(driver)
			.then((rows) => {
				if (gen !== loadGeneration) return;
				installed = rows;
				installedError = false;
			})
			.catch(() => {
				if (gen !== loadGeneration) return;
				installedError = true;
			})
			.finally(() => {
				if (gen === loadGeneration) loadingInstalled = false;
			});

		const catalogPromise = fetchCatalog(apiFetch as unknown as (input: string) => Promise<Response>)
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
				if (gen === loadGeneration) catalogLoading = false;
			});

		void installedPromise;
		void catalogPromise;
	});

	// ── Dialog state ───────────────────────────────────────────────────

	let installOpen = $state(false);
	/** Registry install source — set by the detail page, null for the upload dialog. */
	let installSource = $state<RegistrySource | null>(null);
	let upgradeOpen = $state(false);
	let upgradePackage = $state('');
	/** Registry upgrade source — the newest catalog release when one exists,
	 *  null for the upload dialog. */
	let upgradeSource = $state<RegistrySource | null>(null);
	let uninstallOpen = $state(false);
	let uninstallPackage = $state('');
	let uninstallRecord = $state<Record<string, unknown> | null>(null);

	function openUploadInstall() {
		installSource = null;
		installOpen = true;
	}

	function openUpgrade(name: string) {
		const entry = catalog?.packages.find((p) => p.name === name);
		const latest = entry ? latestVersion(entry.versions) : null;
		upgradeSource =
			latest && entry?.installed_version && versionNewerThan(latest, entry.installed_version)
				? { name, version: latest }
				: null;
		upgradePackage = name;
		upgradeOpen = true;
	}

	function openUninstall(row: InstalledRow) {
		uninstallPackage = row.name;
		uninstallRecord = row as unknown as Record<string, unknown>;
		uninstallOpen = true;
	}

	function jobLanded() {
		refreshSignal += 1;
		loadingInstalled = true;
	}

	function openDetail(name: string) {
		goto(resolve('/Configure/packages/[name]', { name }));
	}
</script>

<svelte:head>
	<title>{m.configure_packages_page_title()}</title>
</svelte:head>

<div class="page">
	<PageHeader title={m.configure_packages_title()} subtitle={m.configure_packages_subtitle()}>
		{#snippet actions()}
			<Can doctype="core.Domain" action="create">
				<Button variant="primary" size="sm" onclick={openUploadInstall}>
					{#snippet iconLeft()}
						<Plus size={14} strokeWidth={2} aria-hidden="true" />
					{/snippet}
					{m.configure_packages_upload_button()}
				</Button>
			</Can>
		{/snippet}
	</PageHeader>

	<PackageBrowser
		entries={catalog?.enabled ? catalog.packages : []}
		catalogEnabled={catalog?.enabled ?? false}
		{catalogFailed}
		{catalogLoading}
		{installed}
		{loadingInstalled}
		{installedError}
		onopen={openDetail}
		onupgrade={openUpgrade}
		onuninstall={openUninstall}
	/>

	<InstallPackageDialog bind:open={installOpen} source={installSource} oninstalled={jobLanded} />
	<UpgradePackageDialog
		bind:open={upgradeOpen}
		packageName={upgradePackage}
		source={upgradeSource}
		onchanged={jobLanded}
	/>
	<UninstallPackageDialog
		bind:open={uninstallOpen}
		packageName={uninstallPackage}
		record={uninstallRecord}
		onchanged={jobLanded}
	/>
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
</style>
