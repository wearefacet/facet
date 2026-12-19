<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import {
		FileText,
		ArrowLeft,
		ShieldCheck,
		GitBranch,
		ExternalLink,
		Info,
		Check
	} from '@lucide/svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import {
		latestVersion,
		versionNewerThan,
		fetchReadme,
		planRegistryPackage,
		type CatalogEntry,
		type PackagePlan,
		type FetchImpl
	} from '$lib/packages/packagesClient.js';
	import { monogram } from '$lib/packages/monogram.js';
	import { apiFetch } from '$lib/session.svelte.js';
	import { can } from '$lib/permissions.svelte';
	import {
		renderMarkdown,
		highlightCode,
		type Segment
	} from '$lib/components/features/chat/markdown-renderer';

	/**
	 * PackageDetailView — the marketplace's package page: the header
	 * (monogram, verified/community pill, byline, summary, tag chips), the
	 * README article rendered through the app's allowlisted markdown
	 * renderer, and the aside cards — Version (selectable releases + the
	 * install/update action), Capabilities and Requirements (the real
	 * `planRegistryPackage` dry run, only for roles with template-create
	 * rights), License, Repository, and Vendor.
	 *
	 * Pure view: the catalog entry arrives through props (the host owns the
	 * load and the not-found state); the README and the plan fetch here
	 * through the injectable `fetchImpl`; install/update/back/tag/more
	 * actions emit to the host, which owns the dialogs and navigation.
	 */
	let {
		entry,
		publisherCount = 1,
		fetchImpl = apiFetch as unknown as FetchImpl,
		onback,
		oninstall,
		onupdate,
		ontag,
		onmore
	}: {
		/** The catalog entry to render — the host re-fetches it after a job
		 *  lands, so the installed state refreshes in place. */
		entry: CatalogEntry;
		/** How many catalog packages share the entry's publisher — the vendor card's meta. */
		publisherCount?: number;
		/** Injectable fetch — defaults to `apiFetch`. Stories stub it. */
		fetchImpl?: FetchImpl;
		onback: () => void;
		/** Install the selected release. */
		oninstall: (name: string, version: string) => void;
		/** Update to the selected (newer) release. */
		onupdate: (name: string, version: string) => void;
		/** A tag chip was pressed — the host browses that tag. */
		ontag: (tag: string) => void;
		/** More-from-vendor pressed — the host searches that publisher. */
		onmore: (publisher: string) => void;
	} = $props();

	// ── Version card ─────────────────────────────────────────────────────

	// svelte-ignore state_referenced_locally — intentional initial seeding
	let selected = $state(latestVersion(entry.versions) ?? '');

	const latest = $derived(latestVersion(entry.versions));
	const installedVersion = $derived(
		entry.installed_version !== null && entry.installed_status !== 'uninstalled'
			? entry.installed_version
			: null
	);

	/** The release rows: every version with its release date/notes when the
	 *  index carries them, plus the latest/installed markers. */
	const versionRows = $derived(
		entry.versions.map((version) => {
			const release = entry.releases.find((r) => r.version === version);
			return {
				version,
				date: release?.date ?? '',
				notes: release?.notes ?? '',
				isLatest: version === latest,
				isInstalled: version === installedVersion
			};
		})
	);

	/** The action under the version rows: install a fresh package, update
	 *  forward, or — when the selection is older than the installed
	 *  release — no action at all and a note (updates only move forward). */
	const action = $derived.by(() => {
		if (!selected) return null;
		if (installedVersion === selected) return { kind: 'installed' as const };
		if (installedVersion && versionNewerThan(selected, installedVersion))
			return { kind: 'update' as const };
		if (installedVersion) return { kind: 'older' as const };
		return { kind: 'install' as const };
	});

	/** The capabilities' domain rows: each provided domain with the count
	 *  of the plan's qualified doctypes that land in it. */
	const domainRows = $derived.by(() => {
		const current = plan;
		if (!current) return [];
		return current.domains.map((domain) => ({
			...domain,
			doctypes: current.doctypes.filter((dt) => dt.startsWith(`${domain.provided}.`)).length
		}));
	});

	// ── License card ─────────────────────────────────────────────────

	/** The SPDX ids the license card describes and links — anything else
	 *  renders the generic note and no link. */
	const LICENSE_SPDX = ['Apache-2.0', 'MIT', 'BSD-3-Clause', 'BSD-2-Clause', 'MPL-2.0'] as const;

	const licenseNote = $derived.by(() => {
		switch (entry.license) {
			case 'Apache-2.0':
				return m.configure_packages_detail_license_note_apache();
			case 'MIT':
				return m.configure_packages_detail_license_note_mit();
			case 'BSD-3-Clause':
			case 'BSD-2-Clause':
				return m.configure_packages_detail_license_note_bsd();
			case 'MPL-2.0':
				return m.configure_packages_detail_license_note_mpl();
			default:
				return m.configure_packages_detail_license_note_generic();
		}
	});

	const licenseUrl = $derived(
		(LICENSE_SPDX as readonly string[]).includes(entry.license)
			? `https://spdx.org/licenses/${encodeURIComponent(entry.license)}.html`
			: ''
	);

	// ── README ───────────────────────────────────────────────────────────

	type ReadmeState = 'absent' | 'loading' | 'ready' | 'failed';
	let readmeState = $state<ReadmeState>('absent');
	let readmeText = $state('');
	let readmeGeneration = 0;

	const readmeSegments = $derived<Segment[]>(
		readmeState === 'ready' ? renderMarkdown(readmeText) : []
	);

	$effect(() => {
		const name = entry.name;
		if (!entry.readme_url) {
			readmeState = 'absent';
			return;
		}
		readmeState = 'loading';
		const gen = ++readmeGeneration;
		fetchReadme(fetchImpl, name)
			.then((text) => {
				if (gen !== readmeGeneration) return;
				readmeText = text;
				readmeState = 'ready';
			})
			.catch(() => {
				if (gen !== readmeGeneration) return;
				readmeState = 'failed';
			});
	});

	// ── Plan (capabilities + requirements) ───────────────────────────────

	/** The dry run needs the template-create grant — the same surfaces the
	 *  install dialog's plan review renders. Others install without it. */
	const plannable = $derived(can('iam.RoleTemplate', 'create') && latest !== null);

	type PlanState = 'loading' | 'ready' | 'failed';
	let planState = $state<PlanState>('loading');
	let plan = $state<PackagePlan | null>(null);
	let planGeneration = 0;

	$effect(() => {
		if (!plannable) return;
		planState = 'loading';
		const gen = ++planGeneration;
		planRegistryPackage(fetchImpl, { name: entry.name, version: latest ?? '' })
			.then((p) => {
				if (gen !== planGeneration) return;
				plan = p;
				planState = 'ready';
			})
			.catch(() => {
				if (gen !== planGeneration) return;
				planState = 'failed';
			});
	});

	// ── Header helpers ───────────────────────────────────────────────────

	const title = $derived(entry.title || entry.name);
	const updatedDate = $derived(
		latest ? (entry.releases.find((r) => r.version === latest)?.date ?? '') : ''
	);
	const siteHost = $derived(entry.site.replace(/^https?:\/\//, ''));
	const repoHost = $derived(entry.repository.replace(/^https?:\/\//, ''));
</script>

<div class="detail">
	<button type="button" class="back" onclick={onback}>
		<ArrowLeft size={15} strokeWidth={2} aria-hidden="true" />
		{m.configure_packages_back()}
	</button>

	<!-- ── Header ─────────────────────────────────────────────────────── -->
	<header class="head">
		<div class="monogram" aria-hidden="true">{monogram(entry.title, entry.name)}</div>
		<div class="head-text">
			<div class="title-row">
				<h1 class="title">{title}</h1>
				{#if entry.verified === true}
					<span class="pill pill-verified">
						<ShieldCheck size={13} strokeWidth={2.2} aria-hidden="true" />
						{m.configure_packages_badge_verified()}
					</span>
				{:else if entry.verified === false}
					<span class="pill pill-community">{m.configure_packages_badge_community()}</span>
				{/if}
			</div>
			<p class="byline">
				{#if updatedDate}
					{m.configure_packages_detail_byline({ publisher: entry.publisher, date: updatedDate })}
				{:else if entry.publisher}
					{m.packages_publisher({ publisher: entry.publisher })}
				{/if}
			</p>
			{#if entry.summary}
				<p class="summary">{entry.summary}</p>
			{/if}
			{#if entry.tags.length > 0}
				<div class="tags">
					{#each entry.tags as tag (tag)}
						<button type="button" class="tag" onclick={() => ontag(tag)}>#{tag}</button>
					{/each}
				</div>
			{/if}
		</div>
	</header>

	<!-- ── Body: README + aside ─────────────────────────────────────── -->
	<div class="body" class:no-readme={readmeState === 'absent'}>
		{#if readmeState !== 'absent'}
			<article class="readme">
				<div class="readme-label">
					<FileText size={14} strokeWidth={1.8} aria-hidden="true" />
					{#if readmeState === 'ready'}
						{m.configure_packages_readme_label({ version: latest ?? '' })}
					{:else}
						{m.configure_packages_readme_loading()}
					{/if}
				</div>
				{#if readmeState === 'failed'}
					<p class="readme-note" role="alert">{m.configure_packages_readme_failed()}</p>
				{:else if readmeState === 'ready' && readmeSegments.length === 0}
					<p class="readme-note">{m.configure_packages_readme_failed()}</p>
				{:else if readmeState === 'ready'}
					{#each readmeSegments as seg, i (`${seg.kind}:${i}`)}
						{#if seg.kind === 'html'}
							<!-- eslint-disable svelte/no-at-html-tags -- html segments are
								built by the shared markdown renderer: inline tags are
								allowlisted, attributes stripped, unknown tags escaped. -->
							{@html seg.html}
							<!-- eslint-enable svelte/no-at-html-tags -->
						{:else if seg.kind === 'code'}
							<!-- eslint-disable svelte/no-at-html-tags -- highlight.js
								escapes the source; only its own span markup is emitted. -->
							<pre class="readme-code"><code>{@html highlightCode(seg.code, seg.lang)}</code></pre>
							<!-- eslint-enable svelte/no-at-html-tags -->
						{/if}
					{/each}
				{/if}
			</article>
		{/if}

		<aside class="aside">
			{#if versionRows.length > 0}
				<section class="card">
					<div class="card-head-row">
						<h2 class="card-title">{m.configure_packages_detail_version()}</h2>
						<span class="card-side">
							{#if installedVersion}
								{m.configure_packages_detail_installed_line({ version: installedVersion })}
							{:else}
								{m.configure_packages_detail_not_installed()}
							{/if}
						</span>
					</div>
					<div class="version-rows">
						{#each versionRows as row (row.version)}
							<button
								type="button"
								class="version-row"
								class:selected={row.version === selected}
								aria-pressed={row.version === selected}
								onclick={() => (selected = row.version)}
							>
								<span class="version-line">
									<span class="version-id">
										{row.version}
										{#if row.isLatest}
											<span class="version-badge">{m.configure_packages_badge_latest()}</span>
										{/if}
										{#if row.isInstalled}
											<span class="version-badge">{m.configure_packages_badge_row_installed()}</span
											>
										{/if}
									</span>
									{#if row.date}
										<span class="version-date">{row.date}</span>
									{/if}
								</span>
								{#if row.notes}
									<span class="version-notes">{row.notes}</span>
								{/if}
							</button>
						{/each}
					</div>
					<Can doctype="core.Domain" action="create">
						{#if action?.kind === 'installed'}
							<button type="button" class="action" disabled>
								{m.configure_packages_detail_installed_action()}
							</button>
						{:else if action?.kind === 'update'}
							<button type="button" class="action" onclick={() => onupdate(entry.name, selected)}>
								{m.configure_packages_detail_update_to({ version: selected })}
							</button>
						{:else if action?.kind === 'install'}
							<button type="button" class="action" onclick={() => oninstall(entry.name, selected)}>
								{m.configure_packages_detail_install({ version: selected })}
							</button>
						{:else if action?.kind === 'older'}
							<p class="older-note">
								<Info size={13} strokeWidth={2} aria-hidden="true" />
								{m.configure_packages_detail_older_note({
									version: selected,
									installed: installedVersion ?? ''
								})}
							</p>
						{/if}
					</Can>
				</section>
			{/if}

			<!-- Capabilities — the real dry-run plan, for template creators. -->
			{#if plannable}
				<section class="card">
					<h2 class="card-title">{m.configure_packages_detail_capabilities()}</h2>
					{#if planState === 'loading'}
						<p class="plan-note" role="status">{m.configure_packages_detail_plan_loading()}</p>
					{:else if planState === 'failed' || !plan}
						<p class="plan-note" role="alert">{m.configure_packages_detail_plan_failed()}</p>
					{:else}
						{@const p = plan}
						<div class="cap-group">
							<div class="cap-label">{m.packages_domains_label()} · {p.domains.length}</div>
							{#each domainRows as domain, index (index)}
								<div class="cap-row">
									<span class="mono"
										>{domain.target === domain.provided
											? domain.provided
											: `${domain.provided} → ${domain.target}`}</span
									>
									{#if domain.doctypes > 0}
										<span class="cap-side"
											>{m.configure_packages_detail_doctypes_count({
												count: domain.doctypes
											})}</span
										>
									{/if}
								</div>
							{/each}
						</div>
						{#if p.role_templates.length > 0}
							<div class="cap-group">
								<div class="cap-label">
									{m.packages_templates_label()} · {p.role_templates.length}
								</div>
								<div class="cap-chips">
									{#each p.role_templates as template, index (index)}
										<span class="chip">{template}</span>
									{/each}
								</div>
							</div>
						{/if}
						<div class="cap-group">
							<div class="cap-label">{m.packages_apps_label()} · {p.apps.length}</div>
							{#if p.apps.length === 0}
								<p class="cap-note">{m.configure_packages_detail_no_apps()}</p>
							{:else}
								{#each p.apps as app, index (index)}
									<div class="cap-row">
										<span>{app.slug}</span>
										{#if app.rights !== null}
											<span class="cap-side"
												>{m.configure_packages_detail_rights_count({ count: app.rights })}</span
											>
										{/if}
									</div>
								{/each}
							{/if}
						</div>
						{#if p.seed_documents > 0}
							<p class="cap-seeds">{m.packages_seeds_label()}: {p.seed_documents}</p>
						{/if}
					{/if}
				</section>

				<!-- Requirements — the manifest's facet range + required domains.
					A rendered card means the dry run passed, so every row is
					met: the facet range matches this build (which the plan
					echoes as `facet_version`) and the required domains exist. -->
				{#if planState === 'ready' && plan}
					<section class="card">
						<h2 class="card-title">{m.configure_packages_detail_requirements()}</h2>
						<div class="req req-ok">
							<Check size={15} strokeWidth={2.2} aria-hidden="true" />
							<div class="req-text">
								<span
									><span class="mono req-label">facet</span>
									<span class="mono"
										>{m.configure_packages_detail_facet_value({ range: plan.facet })}</span
									></span
								>
								<span class="req-note">
									{#if plan.facet_version}
										{m.configure_packages_detail_facet_note_running({
											version: plan.facet_version
										})}
									{:else}
										{m.configure_packages_detail_facet_note()}
									{/if}
								</span>
							</div>
						</div>
						{#each plan.requires_domains as domain (domain)}
							<div class="req req-ok">
								<Check size={15} strokeWidth={2.2} aria-hidden="true" />
								<div class="req-text">
									<span class="mono">{domain}</span>
									<span class="req-note">{m.configure_packages_detail_domain_note()}</span>
								</div>
							</div>
						{/each}
					</section>
				{/if}
			{/if}

			{#if entry.license}
				<section class="card">
					<div class="card-head-row">
						<h2 class="card-title">{m.configure_packages_detail_license()}</h2>
						<span class="card-side mono license">{entry.license}</span>
					</div>
					<p class="license-note">{licenseNote}</p>
					{#if licenseUrl}
						<a
							class="license-link"
							href={licenseUrl}
							target="_blank"
							rel="noopener noreferrer external"
						>
							{m.configure_packages_detail_license_link()}
						</a>
					{/if}
				</section>
			{/if}

			{#if entry.repository}
				<section class="card">
					<h2 class="card-title">{m.configure_packages_detail_repository()}</h2>
					<a
						class="repo"
						href={entry.repository}
						target="_blank"
						rel="noopener noreferrer external"
					>
						<GitBranch size={15} strokeWidth={1.8} aria-hidden="true" />
						<span class="repo-label mono">{repoHost}</span>
						<ExternalLink size={13} strokeWidth={1.8} aria-hidden="true" />
					</a>
				</section>
			{/if}

			{#if entry.publisher}
				<section class="card">
					<h2 class="card-title">{m.configure_packages_detail_vendor()}</h2>
					<div class="vendor">
						<div class="vendor-badge" aria-hidden="true">
							{entry.publisher.slice(0, 1).toUpperCase()}
						</div>
						<div class="vendor-text">
							<span class="vendor-name">{entry.publisher}</span>
							<span class="vendor-meta">
								{#if entry.site}
									{m.configure_packages_detail_vendor_meta({
										count: publisherCount,
										site: siteHost
									})}
								{:else}
									{m.configure_packages_detail_vendor_count({ count: publisherCount })}
								{/if}
							</span>
						</div>
					</div>
					<button type="button" class="more" onclick={() => onmore(entry.publisher)}>
						{m.configure_packages_detail_more_from({ publisher: entry.publisher })}
					</button>
				</section>
			{/if}
		</aside>
	</div>
</div>

<style>
	.detail {
		display: flex;
		flex-direction: column;
		gap: 26px;
	}

	.back {
		align-self: flex-start;
		display: inline-flex;
		align-items: center;
		gap: 6px;
		background: none;
		border: 0;
		padding: 6px 0;
		min-height: 34px;
		color: var(--text-2);
		font: inherit;
		font-size: 13px;
		cursor: pointer;
	}

	.back:hover {
		color: var(--text);
	}

	.back:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
		border-radius: 4px;
	}

	/* ── Header ───────────────────────────────────────────────────────── */
	.head {
		display: flex;
		gap: 20px;
		align-items: flex-start;
		padding-bottom: 24px;
		border-bottom: 1px solid var(--border);
	}

	.monogram {
		width: 64px;
		height: 64px;
		flex: none;
		border-radius: var(--r-lg);
		background: var(--surface-2);
		border: 1px solid var(--border);
		color: var(--accent-ink);
		display: flex;
		align-items: center;
		justify-content: center;
		font-weight: 700;
		font-size: 21px;
	}

	.head-text {
		display: flex;
		flex-direction: column;
		gap: 7px;
		min-width: 0;
	}

	.title-row {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 12px;
	}

	.title {
		margin: 0;
		font-family: var(--font-display);
		font-size: 26px;
		font-weight: 600;
		letter-spacing: -0.01em;
		color: var(--text);
	}

	.pill {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		border-radius: var(--r-pill);
		padding: 4px 10px;
		font-size: 11.5px;
		font-weight: 600;
	}

	.pill-verified {
		color: var(--ok);
		background: var(--ok-weak);
	}

	.pill-community {
		color: var(--text-2);
		background: var(--sunken);
		border: 1px solid var(--border);
	}

	.byline {
		margin: 0;
		color: var(--text-3);
		font-size: 13.5px;
	}

	.summary {
		margin: 0;
		color: var(--text-2);
		line-height: 1.55;
		max-width: 680px;
		font-size: 14px;
	}

	.tags {
		display: flex;
		flex-wrap: wrap;
		gap: 6px;
		margin-top: 2px;
	}

	.tag {
		font: inherit;
		font-size: 12px;
		color: var(--text-2);
		background: var(--sunken);
		border: 1px solid var(--border);
		border-radius: var(--r-sm);
		padding: 4px 9px;
		min-height: 26px;
		cursor: pointer;
	}

	.tag:hover {
		color: var(--accent-ink);
		border-color: var(--accent-ink);
	}

	.tag:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	/* ── Body layout ──────────────────────────────────────────────────── */
	.body {
		display: flex;
		flex-wrap: wrap;
		gap: 32px;
		align-items: flex-start;
	}

	.readme {
		flex: 999 1 480px;
		min-width: 0;
		display: flex;
		flex-direction: column;
		gap: 12px;
	}

	.readme-label {
		display: flex;
		align-items: center;
		gap: 8px;
		color: var(--text-3);
		font-family: var(--font-mono);
		font-size: 11.5px;
		letter-spacing: 0.05em;
		padding-bottom: 10px;
		border-bottom: 1px solid var(--border);
	}

	.readme-note {
		margin: 0;
		color: var(--text-3);
		font-size: 13px;
	}

	.readme :global(p) {
		margin: 0 0 10px;
		color: var(--text-2);
		line-height: 1.65;
		font-size: 14px;
	}

	.readme :global(p:last-child) {
		margin-bottom: 0;
	}

	.readme :global(h1),
	.readme :global(h2),
	.readme :global(h3),
	.readme :global(h4) {
		font-family: var(--font-display);
		font-weight: 600;
		color: var(--text);
		margin: 18px 0 6px;
		line-height: 1.3;
	}

	.readme :global(h1) {
		font-size: 19px;
	}

	.readme :global(h2) {
		font-size: 17px;
	}

	.readme :global(h3) {
		font-size: 15px;
	}

	.readme :global(h4) {
		font-size: 13.5px;
	}

	.readme :global(ul),
	.readme :global(ol) {
		margin: 0 0 10px;
		padding-left: 20px;
		color: var(--text-2);
		line-height: 1.6;
		font-size: 14px;
	}

	.readme :global(ul) {
		list-style: disc;
	}

	.readme :global(ol) {
		list-style: decimal;
	}

	.readme :global(li) {
		margin: 4px 0;
	}

	.readme :global(li::marker) {
		color: var(--accent-ink);
	}

	.readme :global(code) {
		font-family: var(--font-mono);
		font-size: 12.5px;
		background: var(--sunken);
		border: 1px solid var(--border);
		border-radius: 4px;
		padding: 1px 5px;
	}

	.readme :global(blockquote) {
		margin: 10px 0;
		padding: 8px 14px;
		border-left: 3px solid var(--accent);
		background: var(--accent-weak);
		border-radius: 0 var(--r-sm) var(--r-sm) 0;
		color: var(--text-2);
	}

	.readme :global(a) {
		color: var(--accent-ink);
		text-decoration: underline;
		text-underline-offset: 2px;
	}

	.readme :global(hr) {
		border: none;
		border-top: 1px solid var(--border);
		margin: 14px 0;
	}

	.readme :global(img) {
		max-width: 100%;
		height: auto;
		border-radius: var(--r);
		border: 1px solid var(--border);
	}

	.readme :global(mark) {
		background: var(--accent-weak);
		color: var(--text);
		border-radius: 3px;
		padding: 0 3px;
	}

	.readme :global(table) {
		border-collapse: collapse;
		width: 100%;
		font-size: 13px;
		margin: 0 0 12px;
	}

	.readme :global(th),
	.readme :global(td) {
		padding: 7px 10px;
		border: 1px solid var(--border);
		text-align: left;
	}

	.readme :global(th) {
		background: var(--sunken);
		font-weight: 600;
	}

	.readme-code {
		margin: 0 0 12px;
		background: var(--sunken);
		border: 1px solid var(--border);
		border-radius: var(--r);
		padding: 12px 14px;
		overflow-x: auto;
	}

	.readme-code code {
		display: block;
		font-family: var(--font-mono);
		font-size: 12.5px;
		line-height: 1.55;
		color: var(--text);
		background: none;
		border: none;
		padding: 0;
		white-space: pre;
	}

	/* ── Aside cards ──────────────────────────────────────────── */
	.aside {
		flex: 1 1 300px;
		min-width: 0;
		display: flex;
		flex-direction: column;
		gap: 16px;
		max-width: 380px;
	}

	/* Without a README the aside spans the row: the cards flow as a
	   grid instead of stranding in a narrow column beside empty space. */
	.body.no-readme .aside {
		flex: 1 1 100%;
		max-width: none;
		display: grid;
		grid-template-columns: repeat(auto-fill, minmax(340px, 1fr));
		align-items: start;
	}

	.card {
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		padding: 16px;
		display: flex;
		flex-direction: column;
		gap: 12px;
	}

	.card-head-row {
		display: flex;
		justify-content: space-between;
		align-items: baseline;
		gap: 8px;
	}

	.card-title {
		margin: 0;
		font-size: 13.5px;
		font-weight: 600;
		color: var(--text);
	}

	.card-side {
		color: var(--text-3);
		font-size: 12px;
		text-align: right;
	}

	.license {
		color: var(--accent-ink);
		font-size: 12.5px;
	}

	.license-note {
		margin: 0;
		color: var(--text-3);
		font-size: 12.5px;
		line-height: 1.5;
	}

	.license-link {
		align-self: flex-start;
		color: var(--accent-ink);
		font-size: 13px;
		text-decoration: none;
		padding: 2px 0;
	}

	.license-link:hover {
		text-decoration: underline;
	}

	.license-link:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
		border-radius: 4px;
	}

	/* Version rows */
	.version-rows {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.version-row {
		text-align: left;
		font: inherit;
		color: var(--text);
		cursor: pointer;
		display: flex;
		flex-direction: column;
		gap: 4px;
		padding: 9px 11px;
		border-radius: var(--r);
		border: 1px solid var(--border);
		background: var(--sunken);
	}

	.version-row:hover {
		border-color: var(--border-strong);
	}

	.version-row.selected {
		border-color: var(--accent-ink);
		background: var(--accent-weak);
	}

	.version-row:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	.version-line {
		display: flex;
		justify-content: space-between;
		gap: 8px;
		width: 100%;
	}

	.version-id {
		font-family: var(--font-mono);
		font-weight: 500;
		font-size: 13px;
	}

	.version-badge {
		color: var(--accent-ink);
		font-weight: 500;
		font-size: 11.5px;
		margin-left: 4px;
	}

	.version-date {
		color: var(--text-3);
		font-size: 11.5px;
		font-family: var(--font-mono);
	}

	.version-notes {
		color: var(--text-2);
		font-size: 12px;
		line-height: 1.45;
	}

	.action {
		min-height: 40px;
		border-radius: var(--r);
		font: inherit;
		font-weight: 600;
		cursor: pointer;
		border: 0;
		background: var(--accent);
		color: var(--on-accent);
	}

	.action:hover {
		background: var(--accent-press);
	}

	.action:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	.action:disabled {
		cursor: default;
		border: 1px solid var(--border);
		background: var(--sunken);
		color: var(--text-3);
	}

	.older-note {
		margin: 0;
		display: flex;
		gap: 6px;
		align-items: flex-start;
		color: var(--text-3);
		font-size: 12px;
		line-height: 1.5;
	}

	.older-note :global(svg) {
		flex: none;
		margin-top: 2px;
	}

	/* Plan sections */
	.plan-note {
		margin: 0;
		color: var(--text-3);
		font-size: 12.5px;
	}

	.cap-group {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.cap-label {
		font-family: var(--font-mono);
		font-size: 10.5px;
		letter-spacing: 0.1em;
		color: var(--text-3);
		text-transform: uppercase;
	}

	.cap-row {
		display: flex;
		justify-content: space-between;
		gap: 8px;
		padding: 7px 10px;
		background: var(--sunken);
		border-radius: var(--r-sm);
		font-size: 12.5px;
	}

	.cap-side {
		color: var(--text-3);
		font-size: 12px;
	}

	.cap-chips {
		display: flex;
		flex-wrap: wrap;
		gap: 6px;
	}

	.chip {
		padding: 4px 8px;
		background: var(--sunken);
		border: 1px solid var(--border);
		border-radius: var(--r-sm);
		font-size: 12px;
		color: var(--text-2);
	}

	.cap-note {
		margin: 0;
		color: var(--text-3);
		font-size: 12.5px;
	}

	.cap-seeds {
		margin: 0;
		color: var(--text-3);
		font-size: 12px;
	}

	/* Requirements */
	.req {
		display: flex;
		gap: 10px;
		align-items: flex-start;
		color: var(--text-3);
	}

	.req :global(svg) {
		flex: none;
		margin-top: 2px;
	}

	/* The dry run passed — every rendered row is met. */
	.req-ok :global(svg) {
		color: var(--ok);
	}

	.req-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
		min-width: 0;
		color: var(--text-2);
		font-size: 13px;
	}

	.req-label {
		font-weight: 500;
		color: var(--text);
	}

	.req-note {
		color: var(--text-3);
		font-size: 11.5px;
		line-height: 1.5;
	}

	/* Repository */
	.repo {
		display: flex;
		align-items: center;
		gap: 10px;
		min-height: 38px;
		padding: 0 12px;
		background: var(--sunken);
		border: 1px solid var(--border);
		border-radius: var(--r);
		color: var(--text);
		text-decoration: none;
	}

	.repo:hover {
		border-color: var(--border-strong);
	}

	.repo:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	.repo-label {
		flex: 1;
		min-width: 0;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
		font-size: 12px;
	}

	.repo :global(svg:last-child) {
		flex: none;
		color: var(--text-3);
	}

	/* Vendor */
	.vendor {
		display: flex;
		align-items: center;
		gap: 12px;
	}

	.vendor-badge {
		width: 34px;
		height: 34px;
		border-radius: 50%;
		background: var(--surface-2);
		border: 1px solid var(--border);
		display: flex;
		align-items: center;
		justify-content: center;
		color: var(--text);
		font-weight: 600;
	}

	.vendor-text {
		display: flex;
		flex-direction: column;
		gap: 1px;
		min-width: 0;
	}

	.vendor-name {
		font-weight: 600;
		color: var(--text);
		font-size: 13.5px;
	}

	.vendor-meta {
		color: var(--text-3);
		font-size: 12px;
	}

	.more {
		align-self: flex-start;
		background: none;
		border: 0;
		padding: 4px 0;
		min-height: 30px;
		color: var(--accent-ink);
		font: inherit;
		font-size: 13px;
		cursor: pointer;
	}

	.more:hover {
		text-decoration: underline;
	}

	.more:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
		border-radius: 4px;
	}

	.mono {
		font-family: var(--font-mono);
	}
</style>
