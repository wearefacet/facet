<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { goto, invalidate } from '$app/navigation';
	import { resolve } from '$app/paths';
	import type { LayoutData } from './$types';
	import { DocumentDataSource } from '$lib/datasource/DocumentDataSource';
	import { documentDependencyKey, subscribeDocumentRefresh } from '$lib/documentSocket.svelte.js';
	import Avatar from '$lib/components/primitives/content/Avatar.svelte';
	import Badge from '$lib/components/primitives/data/Badge.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Tabs from '$lib/components/primitives/navigation/Tabs.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import { primaryAppOrigin } from '$lib/app/appHosting';
	import { ExternalLink, Rocket } from '@lucide/svelte';
	import * as m from '$lib/paraglide/messages';

	/**
	 * App detail shell — owns the app header, status, actions, and the
	 * Overview / Grants / Settings tab strip. The layout load resolves the
	 * app document once and threads it down via `data` so tab switches do not
	 * refetch (the `documentShowCache` TTL window and the load-derived data
	 * keep the active tab consistent without a network round-trip).
	 */

	let { data, children }: { data: LayoutData; children: import('svelte').Snippet } = $props();

	let { slug, tab } = $derived(data);
	let app = $derived(data.app);
	let appHosting = $derived(data.appHosting ?? []);

	let status = $derived(app.data.status ?? 'draft');
	let statusLabel = $derived(
		status === 'active'
			? m.configure_apps_status_active()
			: status === 'disabled'
				? m.configure_apps_status_disabled()
				: m.configure_apps_status_draft()
	);
	let statusVariant = $derived<'ok' | 'neutral' | 'warn'>(
		status === 'active' ? 'ok' : status === 'disabled' ? 'neutral' : 'warn'
	);
	let initial = $derived((app.data.name || app.data.slug || '?').trim().charAt(0).toUpperCase());
	let clientTypeLabel = $derived(
		app.data.client_type === 'confidential'
			? m.configure_apps_client_confidential_short()
			: m.configure_apps_client_public_short()
	);
	let ownerLabel = $derived(data.ownerName ?? app.data.owner_id ?? null);
	let openOrigin = $derived(primaryAppOrigin(app.data, appHosting));
	let canOpenApp = $derived(
		status === 'active' && Boolean(app.data.active_deployment) && Boolean(openOrigin)
	);

	const activeTabIndex = $derived(tab === 'overview' ? 0 : tab === 'grants' ? 1 : 2);
	const tabDefs = $derived([
		{ label: m.configure_domains_tab_overview() },
		{ label: m.configure_domains_tab_grants(), count: (app.data.grants ?? []).length },
		{ label: m.configure_doctypes_tab_settings() }
	]);

	async function selectTab(index: number): Promise<void> {
		if (index === 0) {
			await goto(resolve('/Configure/apps/[slug]/overview', { slug }));
		} else if (index === 1) {
			await goto(resolve('/Configure/apps/[slug]/grants', { slug }));
		} else {
			await goto(resolve('/Configure/apps/[slug]/settings', { slug }));
		}
	}

	function deployApp(): void {
		void goto(resolve('/Configure/apps/[slug]/deploy', { slug }));
	}

	// Live document refresh: the per-document WebSocket channel re-runs the
	// layout load when any actor mutates the app — a second tab, an automation,
	// or an out-of-band REST flip. The ref's own mutation paths invalidate the
	// cached `show()` themselves, but anything that bypasses the datasource does
	// not; without this the tab kept the pre-mutation `client_type` for up to the
	// 60s TTL. Drop the cached projection first, then re-run the load through the
	// declared dependency — `invalidateAll` alone re-ran the load into the
	// still-warm show cache.
	function refreshApp(): void {
		new DocumentDataSource('app', 'App').doc(data.appId).invalidate();
		void invalidate(documentDependencyKey(data.appId));
	}

	$effect(() => {
		if (typeof window === 'undefined') return;
		return subscribeDocumentRefresh({
			domain: 'app',
			docType: 'App',
			docId: data.appId,
			refresh: refreshApp
		});
	});
</script>

<svelte:head>
	<title>{m.configure_apps_detail_page_title({ name: app.data.name })}</title>
</svelte:head>

<div class="page">
	<nav class="crumbs" aria-label="Breadcrumb">
		<a href={resolve('/Configure/apps')}>{m.configure_apps_title()}</a>
		<span aria-hidden="true">/</span>
		<span class="crumb-current">{app.data.name}</span>
	</nav>

	<header class="app-header">
		<div class="app-head-left">
			<div class="app-avatar">
				<Avatar initials={initial} size="lg" alt={app.data.name} />
			</div>
			<div class="app-head-text">
				<div class="app-title-row">
					<h1>{app.data.name}</h1>
					<Badge variant={statusVariant} size="sm">{statusLabel}</Badge>
				</div>
				<div class="app-meta">
					<span class="mono">{app.data.slug}</span>
					<span aria-hidden="true">·</span>
					<span>{clientTypeLabel}</span>
					{#if ownerLabel}
						<span aria-hidden="true">·</span>
						<span>{m.configure_apps_owned_by_label({ owner: ownerLabel })}</span>
					{/if}
				</div>
			</div>
		</div>
		<div class="app-actions">
			{#if canOpenApp && openOrigin}
				<Button
					variant="secondary"
					href={openOrigin}
					target="_blank"
					rel="noopener noreferrer"
					label={m.configure_apps_open_app()}
				>
					{#snippet iconRight()}<ExternalLink
							size={14}
							strokeWidth={2}
							aria-hidden="true"
						/>{/snippet}
				</Button>
			{:else}
				<Button variant="secondary" disabled title={m.configure_apps_open_app()}>
					{m.configure_apps_open_app()}
				</Button>
			{/if}
			{#if !app.data.no_asset}
				<Can doctype="app.App" action="update">
					<Button variant="primary" onclick={deployApp}>
						{#snippet iconLeft()}<Rocket size={15} strokeWidth={2} aria-hidden="true" />{/snippet}
						{m.configure_apps_deploy_build()}
					</Button>
				</Can>
			{/if}
		</div>
	</header>

	{#if status === 'draft'}
		<div class="resume-banner">
			{m.configure_apps_draft_banner()}
			<a href={resolve('/Configure/apps/new/setup')} class="resume-link"
				>{m.configure_apps_resume_link()}</a
			>
		</div>
	{/if}

	<div class="tabs-wrap">
		<Tabs tabs={tabDefs} active={activeTabIndex} onchange={selectTab} />
	</div>

	<div class="tab-body">
		{@render children?.()}
	</div>
</div>

<style>
	.page {
		padding: 28px 32px 64px;
		max-width: 1120px;
		margin: 0 auto;
	}

	.crumbs {
		display: flex;
		gap: 8px;
		align-items: center;
		font-size: 13px;
		color: var(--text-3);
		margin-bottom: 18px;
	}

	.crumbs a {
		color: var(--text-3);
		text-decoration: none;
	}

	.crumbs a:hover {
		color: var(--text);
	}

	.crumb-current {
		color: var(--text);
	}

	.app-header {
		display: flex;
		flex-wrap: wrap;
		gap: 20px;
		align-items: center;
		justify-content: space-between;
	}

	.app-head-left {
		display: flex;
		gap: 16px;
		align-items: center;
		min-width: 0;
	}

	.app-avatar :global(.avatar) {
		width: 56px;
		height: 56px;
		border-radius: 14px;
		font-size: 22px;
		background: var(--text);
		color: var(--accent);
	}

	.app-head-text {
		min-width: 0;
	}

	.app-title-row {
		display: flex;
		gap: 12px;
		align-items: center;
		flex-wrap: wrap;
	}

	h1 {
		margin: 0;
		font-family: var(--font-display);
		font-size: 26px;
		line-height: 1.2;
		font-weight: 700;
		letter-spacing: -0.01em;
		color: var(--text);
	}

	.app-meta {
		display: flex;
		gap: 10px;
		align-items: center;
		flex-wrap: wrap;
		margin-top: 4px;
		font-size: 13px;
		color: var(--text-3);
	}

	.app-actions {
		display: flex;
		gap: 10px;
		flex-wrap: wrap;
	}

	.mono {
		font-family: var(--font-mono);
	}

	.resume-banner {
		display: flex;
		align-items: center;
		gap: 8px;
		flex-wrap: wrap;
		margin-top: 18px;
		padding: 9px 12px;
		font-size: 13px;
		color: var(--warn);
		background: var(--warn-weak);
		border: 1px solid var(--warn);
		border-radius: var(--r);
	}

	.resume-link {
		margin-left: auto;
		color: inherit;
		font-weight: 600;
		text-decoration: none;
	}

	.resume-link:hover {
		text-decoration: underline;
	}

	.tabs-wrap {
		margin-top: 24px;
	}

	.tab-body {
		min-height: 0;
		margin-top: 24px;
	}
</style>
