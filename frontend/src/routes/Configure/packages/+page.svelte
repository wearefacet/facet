<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Plus, Download, ArrowUpCircle, PackageOpen } from '@lucide/svelte';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import Badge from '$lib/components/primitives/data/Badge.svelte';
	import InstallPackageDialog from '$lib/components/features/configure/InstallPackageDialog.svelte';
	import UpgradePackageDialog from '$lib/components/features/configure/UpgradePackageDialog.svelte';
	import UninstallPackageDialog from '$lib/components/features/configure/UninstallPackageDialog.svelte';
	import {
		fetchCatalog,
		latestVersion,
		type CatalogResponse,
		type RegistrySource
	} from '$lib/packages/packagesClient.js';
	import { apiFetch } from '$lib/session.svelte.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Packages — the admin surface over marketplace packages (plan §4.7).
	 *
	 * Three sections: the catalog (cards from the verified registry index,
	 * hidden while no registry is configured — the catalog route answers
	 * `{enabled: false}`), the installed list (the `core.InstalledPackage`
	 * records read straight through the driver, each with its version,
	 * status, and the upgrade hint when the catalog holds a newer release),
	 * and the three dialogs: install (upload or registry source), upgrade
	 * (dry-run plan → drift + template impact → partial confirmation), and
	 * uninstall (teardown summary → export confirmation).
	 */

	let { data } = $props();

	const driver = $derived(data.driver);

	// ── Installed packages ─────────────────────────────────────────────

	interface InstalledRow {
		name: string;
		version: string;
		publisher: string;
		status: string;
		domainMap: Record<string, string>;
		surfaces: { kind: string; id: string }[];
	}

	let installed = $state<InstalledRow[]>([]);
	let installedError = $state(false);
	let loadingInstalled = $state(true);
	/** Bumped by every completed job — the list reloads. */
	let refreshSignal = $state(0);

	async function loadInstalled(): Promise<InstalledRow[]> {
		const response = await driver
			.domain('core')
			.doctype<Record<string, unknown>>('InstalledPackage')
			.list({
				sort: ['name'],
				items: 200
			});
		return response.data.map((item) => {
			const d = item.data;
			return {
				name: String(d['name'] ?? ''),
				version: String(d['package_version'] ?? ''),
				publisher: String(d['publisher'] ?? ''),
				status: String(d['status'] ?? 'installed'),
				domainMap: asStringMap(d['domain_map']),
				surfaces: asSurfaces(d['surfaces'])
			};
		});
	}

	function asStringMap(value: unknown): Record<string, string> {
		if (!value || typeof value !== 'object') return {};
		const out: Record<string, string> = {};
		for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
			if (typeof v === 'string') out[k] = v;
		}
		return out;
	}

	function asSurfaces(value: unknown): { kind: string; id: string }[] {
		if (!Array.isArray(value)) return [];
		return value
			.filter(
				(s): s is { kind: string; id: string } =>
					!!s &&
					typeof s === 'object' &&
					typeof (s as { kind?: unknown }).kind === 'string' &&
					typeof (s as { id?: unknown }).id === 'string'
			)
			.map((s) => ({ kind: s.kind, id: s.id }));
	}

	// ── Catalog ────────────────────────────────────────────────────────

	let catalog = $state<CatalogResponse | null>(null);
	let catalogFailed = $state(false);

	let loadGeneration = 0;

	$effect(() => {
		// The signal read re-runs the whole load after a job lands; both
		// writes land after the awaits, so the effect does not re-run on its
		// own results.
		void refreshSignal;
		const gen = ++loadGeneration;

		const installedPromise = loadInstalled()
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
			});

		void installedPromise;
		void catalogPromise;
	});

	// ── Dialog state ───────────────────────────────────────────────────

	let installOpen = $state(false);
	/** Registry install source — set by a catalog card, null for the upload dialog. */
	let installSource = $state<RegistrySource | null>(null);
	let upgradeOpen = $state(false);
	let upgradePackage = $state<string | null>(null);
	let uninstallOpen = $state(false);
	let uninstallPackage = $state<string | null>(null);
	let uninstallRecord = $state<Record<string, unknown> | null>(null);

	function openUploadInstall() {
		installSource = null;
		installOpen = true;
	}

	function openCatalogInstall(entry: CatalogResponse['packages'][number]) {
		const version = latestVersion(entry.versions);
		if (!version) return;
		installSource = { name: entry.name, version };
		installOpen = true;
	}

	function openUpgrade(name: string) {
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

	/** The catalog's newer release for an installed package, when one exists. */
	function newerVersion(name: string, installedVersion: string): string | null {
		const entry = catalog?.packages.find((p) => p.name === name);
		const latest = entry ? latestVersion(entry.versions) : null;
		return latest && latest !== installedVersion ? latest : null;
	}

	/** The installed list: one row per `core.InstalledPackage` record —
	 *  an uninstalled record stays listed with its status badge. */
	function statusVariant(status: string): 'ok' | 'warn' | 'neutral' {
		if (status === 'installed') return 'ok';
		if (status === 'partially_upgraded') return 'warn';
		return 'neutral';
	}
</script>

<svelte:head>
	<title>{m.configure_packages_page_title()}</title>
</svelte:head>

<div class="page listing">
	<PageHeader title={m.configure_packages_title()} subtitle={m.configure_packages_subtitle()}>
		{#snippet actions()}
			<Can doctype="core.Domain" action="create">
				<Button variant="primary" size="sm" onclick={openUploadInstall}>
					{#snippet iconLeft()}
						<Plus size={14} strokeWidth={2} aria-hidden="true" />
					{/snippet}
					{m.configure_packages_install_button()}
				</Button>
			</Can>
		{/snippet}
	</PageHeader>

	{#if catalogFailed}
		<p class="catalog-note" role="status">{m.configure_packages_catalog_unavailable()}</p>
	{:else if catalog?.enabled && catalog.packages.length > 0}
		<section class="catalog" aria-label={m.configure_packages_catalog_title()}>
			<h2 class="section-title">{m.configure_packages_catalog_title()}</h2>
			<div class="cards">
				{#each catalog.packages as entry (entry.name)}
					{@const latest = latestVersion(entry.versions)}
					{@const isInstalled =
						entry.installed_version !== null && entry.installed_status !== 'uninstalled'}
					<article class="card">
						<header class="card-head">
							<PackageOpen size={16} strokeWidth={1.8} aria-hidden="true" />
							<div class="card-head-text">
								<p class="card-title">{entry.title || entry.name}</p>
								<p class="card-publisher">
									{entry.name}{entry.publisher
										? ` · ${m.packages_publisher({ publisher: entry.publisher })}`
										: ''}
								</p>
							</div>
						</header>
						<p class="card-summary">{entry.summary}</p>
						<footer class="card-foot">
							{#if isInstalled}
								<Badge variant={statusVariant(entry.installed_status ?? '')}>
									{m.configure_packages_catalog_installed({
										version: entry.installed_version ?? ''
									})}
								</Badge>
								{#if latest && latest !== entry.installed_version}
									<Badge variant="info">
										{m.configure_packages_catalog_update_available({ version: latest })}
									</Badge>
								{/if}
							{:else if latest}
								<Badge variant="neutral">{latest}</Badge>
							{/if}
							<span class="card-spacer"></span>
							{#if entry.readme_url}
								<a
									class="card-readme"
									href={entry.readme_url}
									target="_blank"
									rel="noopener noreferrer external"
								>
									<Download size={12} strokeWidth={1.8} aria-hidden="true" />
									{m.configure_packages_catalog_readme()}
								</a>
							{/if}
							{#if !isInstalled && latest}
								<Can doctype="core.Domain" action="create">
									<Button variant="primary" size="sm" onclick={() => openCatalogInstall(entry)}>
										{m.configure_packages_catalog_install({ version: latest })}
									</Button>
								</Can>
							{/if}
						</footer>
					</article>
				{/each}
			</div>
		</section>
	{/if}

	<section class="installed" aria-label={m.configure_packages_title()}>
		<h2 class="section-title">{m.configure_packages_installed_title()}</h2>
		{#if installedError}
			<p class="catalog-note" role="alert">{m.configure_packages_list_failed()}</p>
		{:else if loadingInstalled}
			<p class="catalog-note" role="status">{m.configure_packages_loading()}</p>
		{:else if installed.length === 0}
			<p class="catalog-note">{m.configure_packages_empty()}</p>
		{:else}
			<ul class="rows">
				{#each installed as row (row.name)}
					{@const isNewer = newerVersion(row.name, row.version)}
					<li class="row">
						<div class="row-main">
							<p class="row-name">
								{row.name}
								<span class="row-version">{row.version}</span>
							</p>
							<p class="row-meta">
								{#if row.publisher}
									{m.packages_publisher({ publisher: row.publisher })} ·
								{/if}
								{m.configure_packages_domains_count({ count: Object.keys(row.domainMap).length })}
							</p>
						</div>
						<Badge variant={statusVariant(row.status)}>{row.status}</Badge>
						{#if isNewer}
							<Badge variant="info">
								{m.configure_packages_catalog_update_available({ version: isNewer })}
							</Badge>
						{/if}
						<span class="row-spacer"></span>
						<div class="row-actions">
							<Can doctype="core.Domain" action="create">
								<Button variant="ghost" size="sm" onclick={() => openUpgrade(row.name)}>
									{#snippet iconLeft()}
										<ArrowUpCircle size={14} strokeWidth={2} aria-hidden="true" />
									{/snippet}
									{m.configure_packages_upgrade_button()}
								</Button>
							</Can>
							<Can doctype="core.Domain" action="delete">
								<Button variant="ghost" size="sm" onclick={() => openUninstall(row)}>
									{m.configure_packages_uninstall_button()}
								</Button>
							</Can>
						</div>
					</li>
				{/each}
			</ul>
		{/if}
	</section>

	<InstallPackageDialog bind:open={installOpen} source={installSource} oninstalled={jobLanded} />
	<UpgradePackageDialog
		bind:open={upgradeOpen}
		packageName={upgradePackage ?? ''}
		onchanged={jobLanded}
	/>
	<UninstallPackageDialog
		bind:open={uninstallOpen}
		packageName={uninstallPackage ?? ''}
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

	.section-title {
		font: var(--font-display);
		font-size: 15px;
		color: var(--text-1);
		margin: 0 0 12px;
	}

	.catalog-note {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
	}

	.cards {
		display: grid;
		grid-template-columns: repeat(auto-fill, minmax(320px, 1fr));
		gap: 14px;
	}

	.card {
		display: flex;
		flex-direction: column;
		gap: 10px;
		padding: 16px;
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		background: var(--surface);
	}

	.card-head {
		display: flex;
		align-items: center;
		gap: 10px;
		color: var(--text-2);
	}

	.card-head-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
		min-width: 0;
	}

	.card-title {
		font-size: 14px;
		font-weight: 600;
		color: var(--text-1);
	}

	.card-publisher {
		font-size: 12px;
		color: var(--text-3);
	}

	.card-summary {
		font-size: 12px;
		color: var(--text-2);
		margin: 0;
	}

	.card-foot {
		display: flex;
		align-items: center;
		gap: 8px;
		flex-wrap: wrap;
		margin-top: auto;
	}

	.card-spacer,
	.row-spacer {
		flex: 1;
	}

	.card-readme {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		font-size: 12px;
		color: var(--text-2);
		text-decoration: none;
	}

	.card-readme:hover {
		color: var(--text-1);
		text-decoration: underline;
	}

	.rows {
		display: flex;
		flex-direction: column;
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		background: var(--surface);
		overflow: hidden;
	}

	.row {
		display: flex;
		align-items: center;
		gap: 12px;
		padding: 12px 16px;
		border-bottom: 1px solid var(--border);
	}

	.row:last-child {
		border-bottom: none;
	}

	.row-main {
		display: flex;
		flex-direction: column;
		gap: 2px;
		min-width: 0;
	}

	.row-name {
		font-size: 13px;
		font-weight: 600;
		color: var(--text-1);
	}

	.row-version {
		font-family: var(--font-mono);
		font-weight: 400;
		font-size: 12px;
		color: var(--text-2);
		margin-left: 6px;
	}

	.row-meta {
		font-size: 11px;
		color: var(--text-3);
	}

	.row-actions {
		display: flex;
		align-items: center;
		gap: 6px;
	}
</style>
