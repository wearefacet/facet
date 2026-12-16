<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { page } from '$app/state';
	import { replaceState } from '$app/navigation';
	import { resolve } from '$app/paths';
	import * as m from '$lib/paraglide/messages';
	import { Search, ShieldCheck } from '@lucide/svelte';
	import Tabs from '$lib/components/primitives/navigation/Tabs.svelte';
	import Badge from '$lib/components/primitives/data/Badge.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import {
		latestVersion,
		versionNewerThan,
		type CatalogEntry
	} from '$lib/packages/packagesClient.js';
	import type { InstalledRow } from '$lib/packages/installed.js';
	import { monogram } from '$lib/packages/monogram.js';

	/**
	 * PackageBrowser — the marketplace surface below the page header: the
	 * Browse / Installed / Updates tabs, the search + tag-chip + verified
	 * filter row, the card grid, and the installed rows. Pure view: data
	 * arrives through props (the host owns the catalog and installed loads),
	 * every action is emitted as a callback — navigation and dialogs live in
	 * the route pages.
	 *
	 * Filtering follows the design spec: whitespace tokens must all match,
	 * a `#tag` token prefix-matches the entry's tags, everything else
	 * substring-matches the name/title/summary/publisher/tags haystack.
	 * Selected tags AND together. The Browse tab counts stay stable (all
	 * packages); the result line and the tag chips reflect the filters.
	 *
	 * `?tag=` / `?q=` deep links (from the detail page's tag chips and the
	 * More-from link) seed the filters once on mount, then strip from the
	 * URL so a reload keeps the user's edits.
	 */
	let {
		entries,
		catalogEnabled,
		catalogFailed,
		catalogLoading,
		installed,
		loadingInstalled,
		installedError,
		onopen,
		onupgrade,
		onuninstall
	}: {
		/** The catalog's entries — empty while the load is in flight. */
		entries: CatalogEntry[];
		/** False when no registry is configured (`{enabled: false}`). */
		catalogEnabled: boolean;
		/** True when the catalog fetch failed. */
		catalogFailed: boolean;
		/** True while the catalog fetch is in flight — suppresses the
		 *  disabled note so a slow registry never flashes it. */
		catalogLoading: boolean;
		/** The installed rows — the Installed tab's data. */
		installed: InstalledRow[];
		loadingInstalled: boolean;
		installedError: boolean;
		/** Open a package's detail page. */
		onopen: (name: string) => void;
		/** Open the upgrade dialog for an installed package — the host picks
		 *  the registry source (newest catalog release) or the upload mode. */
		onupgrade: (name: string) => void;
		/** Open the uninstall dialog for an installed row. */
		onuninstall: (row: InstalledRow) => void;
	} = $props();

	// ── Filter state ─────────────────────────────────────────────────────

	/** 0 browse · 1 installed · 2 updates — in-memory (no URL backing). */
	let tab = $state(0);
	let query = $state('');
	let tags = $state<string[]>([]);
	let verifiedOnly = $state(false);
	let searchInput: HTMLInputElement | null = $state(null);

	$effect(() => {
		// Deep-link seeding — read once, then strip: the params are a hand-off
		// from the detail page, not state the URL owns. Idempotent after the
		// strip, so the reactive re-runs (replaceState, back-nav) stay no-ops.
		const sp = page.url.searchParams;
		const tag = sp.get('tag');
		const q = sp.get('q');
		if (!tag && !q) return;
		if (tag) tags = [tag];
		if (q) query = q;
		// The params were a hand-off only — this page receives no others.
		replaceState(resolve('/Configure/packages'), {});
	});

	function handleKeydown(event: KeyboardEvent) {
		if (event.key !== '/' || !searchInput) return;
		const target = event.target as HTMLElement | null;
		if (
			target &&
			(target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.isContentEditable)
		)
			return;
		event.preventDefault();
		searchInput.focus();
	}

	function toggleTag(tag: string) {
		tags = tags.includes(tag) ? tags.filter((t) => t !== tag) : [...tags, tag];
	}

	function clearFilters() {
		tags = [];
		query = '';
		verifiedOnly = false;
	}

	// ── Derived models ───────────────────────────────────────────────────

	function isInstalledEntry(entry: CatalogEntry): boolean {
		return entry.installed_version !== null && entry.installed_status !== 'uninstalled';
	}

	const showVerifiedToggle = $derived(entries.some((e) => e.verified === true));
	const hasFilters = $derived(tags.length > 0 || query.trim() !== '' || verifiedOnly);

	/** Every active tag filter — the chips and the `#tag` tokens typed in
	 *  the search share one descriptor in the results line. */
	const activeTags = $derived.by(() => {
		const typed = query
			.toLowerCase()
			.split(/\s+/)
			.filter((tok) => tok.startsWith('#') && tok.length > 1)
			.map((tok) => tok.slice(1));
		return [...new Set([...tags, ...typed])];
	});

	const tagChips = $derived.by(() => {
		const counts = new Map<string, number>();
		for (const entry of entries) {
			for (const t of entry.tags) counts.set(t, (counts.get(t) ?? 0) + 1);
		}
		return [...counts.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
	});

	const results = $derived.by(() => {
		const toks = query.toLowerCase().split(/\s+/).filter(Boolean);
		return entries.filter((entry) => {
			if (tab === 1 && !isInstalledEntry(entry)) return false;
			if (tab === 2) {
				const latest = latestVersion(entry.versions);
				if (
					!isInstalledEntry(entry) ||
					!latest ||
					!entry.installed_version ||
					!versionNewerThan(latest, entry.installed_version)
				)
					return false;
			}
			if (verifiedOnly && entry.verified !== true) return false;
			if (!tags.every((t) => entry.tags.includes(t))) return false;
			if (toks.length === 0) return true;
			const hay = [entry.name, entry.title, entry.summary, entry.publisher, ...entry.tags]
				.join(' ')
				.toLowerCase();
			return toks.every((tok) =>
				tok.startsWith('#') ? entry.tags.some((t) => t.startsWith(tok.slice(1))) : hay.includes(tok)
			);
		});
	});

	const updates = $derived.by(() =>
		liveRows.filter((row) => {
			const entry = entries.find((e) => e.name === row.name);
			const latest = entry ? latestVersion(entry.versions) : null;
			return !!latest && versionNewerThan(latest, row.version);
		})
	);

	/** The live installs — the Installed and Updates tabs' rows and count.
	 *  An uninstalled record is kept server-side for the audit trail and the
	 *  reinstall path, but takes no marketplace tab. */
	const liveRows = $derived(installed.filter((row) => row.status !== 'uninstalled'));

	/** The catalog's newer release for an installed row, when one exists. */
	function newerVersion(row: InstalledRow): string | null {
		const entry = entries.find((e) => e.name === row.name);
		const latest = entry ? latestVersion(entry.versions) : null;
		return latest && versionNewerThan(latest, row.version) ? latest : null;
	}

	/** A card's status pill: `Installed`, or `Update {version}` when the
	 *  catalog holds a newer release. Null when not installed. */
	function cardStatus(entry: CatalogEntry): { label: string; update: boolean } | null {
		if (!isInstalledEntry(entry) || !entry.installed_version) return null;
		const latest = latestVersion(entry.versions);
		if (latest && versionNewerThan(latest, entry.installed_version))
			return { label: m.configure_packages_card_update({ version: latest }), update: true };
		return { label: m.configure_packages_badge_installed(), update: false };
	}

	/** The content meta line's label — the version pill for a fresh install. */
	function latestLabel(entry: CatalogEntry): string {
		return latestVersion(entry.versions) ?? '';
	}

	function statusLabel(status: string): string {
		if (status === 'installed') return m.configure_packages_status_installed();
		if (status === 'partially_upgraded') return m.configure_packages_status_partial();
		if (status === 'uninstalled') return m.configure_packages_status_uninstalled();
		return status;
	}

	function statusVariant(status: string): 'ok' | 'warn' | 'neutral' {
		if (status === 'installed') return 'ok';
		if (status === 'partially_upgraded') return 'warn';
		return 'neutral';
	}
</script>

<svelte:window onkeydown={handleKeydown} />

<div class="browser">
	{#if catalogFailed || (!catalogEnabled && !catalogLoading)}
		<!-- No registry (or a failed fetch): the note plus the installed list
				— upgrade/uninstall stay available without a marketplace. -->
		<p class="note" role={catalogFailed ? 'alert' : 'status'}>
			{catalogFailed
				? m.configure_packages_catalog_unavailable()
				: m.configure_packages_catalog_disabled()}
		</p>
		{@render installedList()}
	{:else if catalogLoading && !catalogEnabled}
		<p class="note" role="status">{m.configure_packages_loading()}</p>
	{:else}
		<Tabs
			tabs={[
				{ label: m.configure_packages_tab_browse(), count: entries.length },
				{ label: m.configure_packages_tab_installed(), count: liveRows.length },
				{ label: m.configure_packages_tab_updates(), count: updates.length }
			]}
			bind:active={tab}
		/>

		<div class="controls">
			<label class="search">
				<Search size={16} strokeWidth={1.8} aria-hidden="true" />
				<span class="sr-only">{m.configure_packages_search_aria()}</span>
				<input
					type="search"
					bind:this={searchInput}
					bind:value={query}
					placeholder={m.configure_packages_search_placeholder()}
				/>
				<kbd aria-hidden="true">/</kbd>
			</label>
			{#if showVerifiedToggle}
				<button
					type="button"
					class="verified-btn"
					class:on={verifiedOnly}
					aria-pressed={verifiedOnly}
					onclick={() => (verifiedOnly = !verifiedOnly)}
				>
					<ShieldCheck size={15} strokeWidth={2} aria-hidden="true" />
					{m.configure_packages_verified_only()}
				</button>
			{/if}
		</div>

		{#if tagChips.length > 0}
			<div class="tags-row">
				<span class="tags-label">{m.configure_packages_tags_label()}</span>
				{#each tagChips as [tag, count] (tag)}
					<button
						type="button"
						class="tag-chip"
						class:on={tags.includes(tag)}
						aria-pressed={tags.includes(tag)}
						onclick={() => toggleTag(tag)}
					>
						#{tag}
						<span class="tag-count">{count}</span>
					</button>
				{/each}
				{#if hasFilters}
					<button type="button" class="clear-btn" onclick={clearFilters}>
						{m.configure_packages_clear_filters()}
					</button>
				{/if}
			</div>
		{/if}

		{#if tab === 0}
			<div class="browse">
				<p class="results-line">
					{#if hasFilters}
						{m.configure_packages_results_of({ count: results.length, total: entries.length })}
						{#if activeTags.length > 0}
							<span class="results-tags">
								{m.configure_packages_results_tagged({
									tags: activeTags.map((t) => `#${t}`).join(' + ')
								})}
							</span>
						{/if}
					{:else}
						{m.configure_packages_results_all({ count: entries.length })}
					{/if}
				</p>

				{#if results.length > 0}
					<div class="grid">
						{#each results as entry (entry.name)}
							{@const status = cardStatus(entry)}
							{@const latest = latestLabel(entry)}
							<button
								type="button"
								class="card"
								onclick={() => onopen(entry.name)}
								aria-label={entry.title || entry.name}
							>
								<div class="card-head">
									<div class="monogram" aria-hidden="true">{monogram(entry.title, entry.name)}</div>
									<div class="card-head-text">
										<div class="card-title-row">
											<span class="card-title">{entry.title || entry.name}</span>
											{#if entry.verified === true}
												<span class="verified-pill">
													<ShieldCheck size={13} strokeWidth={2.2} aria-hidden="true" />
													{m.configure_packages_badge_verified()}
												</span>
											{/if}
										</div>
										{#if entry.publisher}
											<span class="card-publisher"
												>{m.packages_publisher({ publisher: entry.publisher })}</span
											>
										{/if}
									</div>
									{#if status}
										<span class="status-pill" class:status-update={status.update}
											>{status.label}</span
										>
									{/if}
								</div>
								{#if entry.summary}
									<p class="card-summary">{entry.summary}</p>
								{/if}
								{#if entry.tags.length > 0}
									<div class="card-tags">
										{#each entry.tags as t (t)}
											<span class="card-tag">#{t}</span>
										{/each}
									</div>
								{/if}
								<div class="card-foot">
									{#if entry.content}
										<span>
											{m.configure_packages_card_meta({
												domains: entry.content.domains,
												templates: entry.content.role_templates,
												apps: entry.content.apps
											})}
										</span>
									{/if}
									{#if latest}
										<span class="card-version"
											>v{latest}{entry.license ? ` · ${entry.license}` : ''}</span
										>
									{/if}
								</div>
							</button>
						{/each}
					</div>
				{:else}
					<div class="empty">
						<p class="empty-title">{m.configure_packages_no_match_title()}</p>
						<p class="empty-body">{m.configure_packages_no_match_body()}</p>
						{#if hasFilters}
							<button type="button" class="empty-clear" onclick={clearFilters}>
								{m.configure_packages_clear_filters()}
							</button>
						{/if}
					</div>
				{/if}
			</div>
		{:else}
			{@render installedList()}
		{/if}
	{/if}
</div>

{#snippet installedList()}
	{#if installedError}
		<p class="note" role="alert">{m.configure_packages_list_failed()}</p>
	{:else if loadingInstalled}
		<p class="note" role="status">{m.configure_packages_loading()}</p>
	{:else if liveRows.length === 0}
		<p class="note">{m.configure_packages_empty()}</p>
	{:else if tab === 2}
		<!-- Updates: only rows the catalog prices a newer release for. -->
		{#if updates.length === 0}
			<p class="note">{m.configure_packages_updates_empty()}</p>
		{:else}
			<ul class="rows">
				{#each updates as row (row.name)}
					{@const target = newerVersion(row) ?? ''}
					<li class="row">
						<button type="button" class="row-main" onclick={() => onopen(row.name)}>
							<span class="row-name">
								{row.name}
								<span class="row-version"
									>{m.packages_upgrade_from_to({ installed: row.version, target })}</span
								>
							</span>
							{#if row.publisher}
								<span class="row-meta">{m.packages_publisher({ publisher: row.publisher })}</span>
							{/if}
						</button>
						<span class="spacer"></span>
						<Can doctype="core.Domain" action="create">
							<Button variant="primary" size="sm" onclick={() => onupgrade(row.name)}>
								{m.configure_packages_card_update({ version: target })}
							</Button>
						</Can>
					</li>
				{/each}
			</ul>
		{/if}
	{:else}
		<!-- Installed: the live installs with their status and affordances —
				an uninstalled record takes no tab at all. -->
		<ul class="rows">
			{#each liveRows as row (row.name)}
				{@const target = newerVersion(row)}
				<li class="row">
					<button type="button" class="row-main" onclick={() => onopen(row.name)}>
						<span class="row-name">
							{row.name}
							<span class="row-version">v{row.version}</span>
						</span>
						<span class="row-meta">
							{#if row.publisher}
								{m.packages_publisher({ publisher: row.publisher })} ·
							{/if}
							{m.configure_packages_domains_count({ count: Object.keys(row.domainMap).length })}
						</span>
					</button>
					<Badge variant={statusVariant(row.status)}>{statusLabel(row.status)}</Badge>
					{#if target}
						<Badge variant="info">
							{m.configure_packages_card_update({ version: target })}
						</Badge>
					{/if}
					<span class="spacer"></span>
					<div class="row-actions">
						<Can doctype="core.Domain" action="create">
							<Button variant="ghost" size="sm" onclick={() => onupgrade(row.name)}>
								{m.configure_packages_upgrade_button()}
							</Button>
						</Can>
						<Can doctype="core.Domain" action="delete">
							<Button variant="ghost" size="sm" onclick={() => onuninstall(row)}>
								{m.configure_packages_uninstall_button()}
							</Button>
						</Can>
					</div>
				</li>
			{/each}
		</ul>
	{/if}
{/snippet}

<style>
	.browser {
		display: flex;
		flex-direction: column;
		gap: 20px;
	}

	.note {
		font-size: 13px;
		color: var(--text-2);
		margin: 0;
	}

	/* ── Search + verified toggle ─────────────────────────────────────── */
	.controls {
		display: flex;
		flex-wrap: wrap;
		gap: 12px;
		align-items: center;
	}

	.search {
		flex: 1 1 320px;
		display: flex;
		align-items: center;
		gap: 10px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r);
		padding: 0 14px;
		min-height: 44px;
		color: var(--text-3);
	}

	.search:focus-within {
		border-color: var(--accent-ink);
		outline: 1px solid var(--accent-ink);
	}

	.search input {
		flex: 1;
		min-width: 0;
		background: transparent;
		border: 0;
		outline: none;
		color: var(--text);
		font: inherit;
		font-size: 14px;
		height: 42px;
	}

	.search kbd {
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
		border: 1px solid var(--border);
		border-radius: 4px;
		padding: 2px 6px;
	}

	.sr-only {
		position: absolute;
		width: 1px;
		height: 1px;
		overflow: hidden;
		clip: rect(0 0 0 0);
	}

	.verified-btn {
		display: inline-flex;
		align-items: center;
		gap: 8px;
		min-height: 44px;
		padding: 0 16px;
		border-radius: var(--r);
		font: inherit;
		font-weight: 500;
		cursor: pointer;
		border: 1px solid var(--border);
		background: var(--surface);
		color: var(--text-2);
	}

	.verified-btn:hover {
		color: var(--text);
	}

	.verified-btn.on {
		border-color: var(--ok);
		background: var(--ok-weak);
		color: var(--ok);
	}

	.verified-btn:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	/* ── Tag chips ────────────────────────────────────────────────────── */
	.tags-row {
		display: flex;
		flex-wrap: wrap;
		gap: 8px;
		align-items: center;
	}

	.tags-label {
		color: var(--text-3);
		font-size: 13px;
		margin-right: 4px;
	}

	.tag-chip {
		font: inherit;
		font-size: 13px;
		cursor: pointer;
		border-radius: var(--r-pill);
		padding: 5px 12px;
		min-height: 30px;
		border: 1px solid var(--border);
		background: var(--surface);
		color: var(--text-2);
	}

	.tag-chip:hover {
		color: var(--text);
	}

	.tag-chip.on {
		border-color: var(--accent-ink);
		background: var(--accent-weak);
		color: var(--accent-ink);
	}

	.tag-chip:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	.tag-count {
		opacity: 0.7;
	}

	.clear-btn {
		background: none;
		border: 0;
		color: var(--accent-ink);
		font: inherit;
		font-size: 13px;
		cursor: pointer;
		padding: 6px 8px;
		min-height: 30px;
	}

	.clear-btn:hover {
		text-decoration: underline;
	}

	.clear-btn:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
		border-radius: 4px;
	}

	/* ── Result line ──────────────────────────────────────────────────── */
	.results-line {
		color: var(--text-3);
		font-size: 13px;
		margin: 0;
	}

	.results-tags {
		color: var(--text-3);
	}

	/* ── Card grid ────────────────────────────────────────────────────── */
	.grid {
		display: grid;
		grid-template-columns: repeat(auto-fill, minmax(300px, 1fr));
		gap: 16px;
	}

	.card {
		text-align: left;
		font: inherit;
		color: inherit;
		cursor: pointer;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		padding: 18px;
		display: flex;
		flex-direction: column;
		gap: 12px;
		min-height: 200px;
	}

	.card:hover {
		border-color: var(--border-strong);
	}

	.card:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	.card-head {
		display: flex;
		gap: 12px;
		align-items: flex-start;
		width: 100%;
	}

	.monogram {
		width: 42px;
		height: 42px;
		flex: none;
		border-radius: var(--r);
		background: var(--surface-2);
		border: 1px solid var(--border);
		color: var(--accent-ink);
		display: flex;
		align-items: center;
		justify-content: center;
		font-weight: 700;
		font-size: 13px;
		letter-spacing: 0.02em;
	}

	.card-head-text {
		flex: 1;
		min-width: 0;
		display: flex;
		flex-direction: column;
		gap: 2px;
	}

	.card-title-row {
		display: flex;
		align-items: center;
		gap: 8px;
		flex-wrap: wrap;
	}

	.card-title {
		font-size: 15px;
		font-weight: 600;
		color: var(--text);
	}

	.verified-pill {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		color: var(--ok);
		font-size: 11.5px;
		font-weight: 500;
	}

	.card-publisher {
		color: var(--text-3);
		font-size: 12.5px;
	}

	.status-pill {
		flex: none;
		font-size: 11px;
		font-weight: 600;
		border-radius: var(--r-pill);
		padding: 3px 9px;
		background: var(--sunken);
		color: var(--text-2);
		border: 1px solid var(--border);
	}

	.status-update {
		background: var(--accent);
		color: var(--on-accent);
		border-color: var(--accent);
	}

	.card-summary {
		margin: 0;
		color: var(--text-2);
		line-height: 1.5;
		font-size: 13.5px;
	}

	.card-tags {
		display: flex;
		flex-wrap: wrap;
		gap: 6px;
	}

	.card-tag {
		font-size: 11.5px;
		color: var(--text-2);
		background: var(--sunken);
		border-radius: var(--r-sm);
		padding: 3px 8px;
	}

	.card-foot {
		margin-top: auto;
		width: 100%;
		display: flex;
		flex-wrap: wrap;
		justify-content: space-between;
		gap: 8px;
		padding-top: 12px;
		border-top: 1px solid var(--border);
		color: var(--text-3);
		font-size: 12px;
	}

	.card-version {
		font-family: var(--font-mono);
	}

	/* ── Empty state ──────────────────────────────────────────────────── */
	.empty {
		border: 1px dashed var(--border-strong);
		border-radius: var(--r-lg);
		padding: 40px 24px;
		display: flex;
		flex-direction: column;
		align-items: center;
		gap: 8px;
		text-align: center;
	}

	.empty-title {
		margin: 0;
		font-size: 15px;
		font-weight: 600;
		color: var(--text);
	}

	.empty-body {
		margin: 0;
		color: var(--text-3);
		max-width: 420px;
		line-height: 1.5;
		font-size: 13px;
	}

	.empty-clear {
		margin-top: 6px;
		min-height: 38px;
		padding: 0 16px;
		background: var(--accent);
		color: var(--on-accent);
		border: 0;
		border-radius: var(--r);
		font: inherit;
		font-weight: 600;
		cursor: pointer;
	}

	.empty-clear:hover {
		background: var(--accent-press);
	}

	.empty-clear:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 1px;
	}

	/* ── Installed rows ───────────────────────────────────────────────── */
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
		background: none;
		border: 0;
		padding: 0;
		font: inherit;
		color: inherit;
		cursor: pointer;
		text-align: left;
	}

	.row-main:hover .row-name {
		color: var(--accent-ink);
	}

	.row-main:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
		border-radius: 4px;
	}

	.row-name {
		font-size: 13px;
		font-weight: 600;
		color: var(--text);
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

	.spacer {
		flex: 1;
	}
</style>
