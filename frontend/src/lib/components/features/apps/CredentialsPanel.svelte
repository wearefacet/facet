<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { resolve } from '$app/paths';
	import { Power, PowerOff, Rocket } from '@lucide/svelte';
	import Avatar from '$lib/components/primitives/content/Avatar.svelte';
	import Badge from '$lib/components/primitives/data/Badge.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Chip from '$lib/components/primitives/data/Chip.svelte';
	import CopyButton from '$lib/components/primitives/data/CopyButton.svelte';
	import RelativeTime from '$lib/components/primitives/data/RelativeTime.svelte';
	import UrlLink from '$lib/components/primitives/data/UrlLink.svelte';
	import Link from '$lib/components/primitives/navigation/Link.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import type { AppContent, AppHostingConfig } from '$lib/app/appTypes';
	import { bareReferenceId, type DeploymentRow } from '$lib/app/deployments';
	import { redirectDomainsOf } from '$lib/app/appValidation';
	import {
		automaticOriginsForApp,
		primaryAppOrigin,
		stripAutomaticOrigins
	} from '$lib/app/appHosting';
	import { domainLabel, summarizeAppGrants } from '$lib/app/appSummary';
	import * as m from '$lib/paraglide/messages';

	/**
	 * CredentialsPanel — the body of the app detail Overview tab. It shows
	 * the live deployment, read-only identity, access summary, and lifecycle
	 * actions. The host page owns the load, mutations, and navigation; every
	 * action arrives here as a callback and the in-flight flags arrive as
	 * props. Permission gating uses `can('app.App', action)` because the
	 * manifest may not grant every action to every role.
	 */

	let {
		app,
		deployments = [],
		activatingId,
		busy = false,
		onActivateDeployment,
		onSetStatus,
		onDelete: _onDelete,
		onDeploy,
		appHosting = [],
		ownerName = null
	}: {
		/** The loaded app document content. */
		app: AppContent;
		/** Deployment history, newest first. Empty when the read failed. */
		deployments?: DeploymentRow[];
		/** Id of the deployment row that activates now. Disables its button. */
		activatingId?: string;
		/** True while the host runs a lifecycle mutation. Disables the buttons. */
		busy?: boolean;
		/** Points the app's `active_deployment` at the given row. */
		onActivateDeployment: (row: DeploymentRow) => void | Promise<void>;
		/** Applies one lifecycle status transition. */
		onSetStatus: (status: 'active' | 'disabled') => void | Promise<void>;
		/** Kept for compatibility — deletion lives on the Settings tab. */
		onDelete?: () => void;
		/** Opens the deploy flow. The host navigates. */
		onDeploy: () => void;
		/** Automatic address templates from the session. */
		appHosting?: AppHostingConfig;
		/** Resolved owner label, or null when unavailable. */
		ownerName?: string | null;
	} = $props();

	let status = $derived(app.status ?? 'draft');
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
	let deployable = $derived(!app.no_asset);
	let automaticOrigins = $derived(automaticOriginsForApp(app, appHosting));
	let customOrigins = $derived(stripAutomaticOrigins(app.allowed_origins, automaticOrigins));
	let customRedirectDomains = $derived(
		stripAutomaticOrigins(redirectDomainsOf(app.redirect_uris), automaticOrigins)
	);
	let primaryOrigin = $derived(primaryAppOrigin(app, appHosting));
	let grants = $derived(summarizeAppGrants(app.grants));
	let compatibleRoles = $derived([...new Set(app.compatible_roles ?? [])]);
	let ownerLabel = $derived(ownerName ?? app.owner_id ?? null);
	let ownerInitials = $derived(
		(ownerLabel ?? '?')
			.split(/[\s@.]+/)
			.filter(Boolean)
			.slice(0, 2)
			.map((part) => part.charAt(0).toUpperCase())
			.join('') || '?'
	);

	/** The deployment currently pointed at by `active_deployment`. */
	let activeDeployment = $derived(
		app.active_deployment
			? (deployments.find(
					(row) => row.meta.id === bareReferenceId(app.active_deployment!, 'app.Deployment.')
				) ?? null)
			: null
	);

	/** History rows minus the active one (the active row shows inline above). */
	let pastDeployments = $derived(
		activeDeployment
			? deployments.filter((row) => row.meta.id !== activeDeployment?.meta.id)
			: deployments
	);

	let showHistory = $state(false);

	let settingsHref = $derived(resolve('/Configure/apps/[slug]/settings', { slug: app.slug }));
	let grantsHref = $derived(resolve('/Configure/apps/[slug]/grants', { slug: app.slug }));
</script>

<div class="overview-grid">
	<section class="block deployment-card">
		<div class="card-head">
			<h2>{m.configure_apps_live_deployment_title()}</h2>
			<div class="card-head-actions">
				{#if deployable && pastDeployments.length > 0}
					<Button variant="ghost" size="sm" onclick={() => (showHistory = !showHistory)}>
						{m.configure_apps_view_history()}
					</Button>
				{/if}
				{#if deployable}
					<Can doctype="app.App" action="update">
						<Button variant="primary" size="sm" onclick={onDeploy}>
							{#snippet iconLeft()}<Rocket size={13} strokeWidth={2} aria-hidden="true" />{/snippet}
							{m.configure_apps_deploy_button()}
						</Button>
					</Can>
				{/if}
			</div>
		</div>

		{#if deployable}
			{#if activeDeployment}
				<div class="deploy-current">
					<div class="rev-tile mono">r{activeDeployment.data.revision ?? '?'}</div>
					<div class="deploy-main">
						<div class="deploy-title-row">
							<span class="deploy-note">{activeDeployment.data.note || '—'}</span>
							{#if activeDeployment.data.spa}
								<Badge variant="neutral" size="sm">SPA</Badge>
							{/if}
						</div>
						<div class="deploy-meta">
							{m.configure_apps_deployed_prefix()}
							<RelativeTime date={activeDeployment.meta.created_at} />
							<span aria-hidden="true">·</span>
							{m.configure_apps_files_count({ count: activeDeployment.data.files?.length ?? 0 })}
						</div>
					</div>
					{#if primaryOrigin}
						<UrlLink href={primaryOrigin} label={primaryOrigin.replace(/^https?:\/\//, '')} />
					{/if}
				</div>
			{:else}
				<div class="deploy-current">
					<span class="deploy-empty">{m.configure_apps_no_active_deployment()}</span>
				</div>
			{/if}

			<div class="cli-note">
				<div class="cli-note-text">
					{m.configure_apps_cli_note()}
					<button type="button" class="cli-note-link">{m.configure_apps_cli_guide()}</button>
				</div>
			</div>

			{#if showHistory && pastDeployments.length > 0}
				<div class="history">
					<div class="history-title">{m.configure_apps_history_title()}</div>
					{#each pastDeployments as row (row.meta.id)}
						<div class="history-row">
							<span class="rev mono">r{row.data.revision ?? '?'}</span>
							<span class="deploy-note">{row.data.note || '—'}</span>
							<RelativeTime date={row.meta.created_at} />
							<span class="deploy-files"
								>{m.configure_apps_files_count({ count: row.data.files?.length ?? 0 })}</span
							>
							<div class="history-action">
								<Can doctype="app.App" action="update">
									<Button
										variant="ghost"
										size="sm"
										disabled={activatingId === row.meta.id}
										onclick={() => onActivateDeployment(row)}
									>
										{m.configure_apps_activate()}
									</Button>
								</Can>
							</div>
						</div>
					{/each}
				</div>
			{/if}
		{:else}
			<p class="deploy-empty">{m.configure_apps_host_helper_no_asset()}</p>
		{/if}
	</section>

	<section class="block identity-card">
		<div class="card-head">
			<h2>{m.configure_identity_title()}</h2>
			<Link href={settingsHref}>{m.configure_apps_edit_link()}</Link>
		</div>
		<dl>
			<div class="row">
				<dt>{m.configure_domains_display_name_label()}</dt>
				<dd>{app.name}</dd>
			</div>
			<div class="row">
				<dt>{m.configure_apps_slug_label()}</dt>
				<dd class="mono">{app.slug}</dd>
			</div>
			<div class="row">
				<dt>{m.configure_apps_client_id_label()}</dt>
				<dd>
					{#if app.client_id}
						<div class="client-id-row">
							<code class="client-id mono">{app.client_id}</code>
							<CopyButton
								value={app.client_id}
								iconOnly
								size="sm"
								title={m.configure_apps_copy_client_id_aria()}
							/>
						</div>
					{:else}—{/if}
				</dd>
			</div>
			<div class="row">
				<dt>{m.configure_apps_client_type_label()}</dt>
				<dd>
					<span class="strong">
						{app.client_type === 'confidential'
							? m.configure_apps_client_confidential_short()
							: m.configure_apps_client_public_short()}
					</span>
					<span class="muted">
						· {app.client_type === 'confidential'
							? m.configure_apps_client_confidential_note()
							: m.configure_apps_client_public_note()}
					</span>
				</dd>
			</div>
			<div class="row">
				<dt>{m.configure_apps_owner_label()}</dt>
				<dd>
					{#if ownerLabel}
						<div class="owner-row">
							<Avatar initials={ownerInitials} size="sm" alt={ownerLabel} />
							<span>{ownerLabel}</span>
						</div>
					{:else}—{/if}
				</dd>
			</div>
			<div class="row">
				<dt>{m.common_description()}</dt>
				<dd>
					{#if app.description}
						{app.description}
					{:else}
						<span class="muted">
							{m.configure_apps_no_description()}
							<Link href={settingsHref}>{m.configure_apps_add_description()}</Link>
						</span>
					{/if}
				</dd>
			</div>
		</dl>
	</section>

	<aside class="side">
		<section class="block access-card">
			<h2>{m.configure_apps_access_title()}</h2>

			<div class="access-label">{m.configure_domains_tab_grants()}</div>
			<div class="access-big">
				{m.configure_apps_grants_doctypes_count({ count: grants.doctypes })}
			</div>
			<div class="access-sub">
				{m.configure_apps_grants_summary({
					domains: grants.domains.length,
					actions: grants.actions
				})}
			</div>
			{#if grants.domains.length > 0}
				<div class="chips">
					{#each grants.domains as entry (entry.domain)}
						<Chip label={`${domainLabel(entry.domain)} · ${entry.count}`} />
					{/each}
				</div>
			{/if}
			<Link href={grantsHref}>{m.configure_apps_review_grants_link()}</Link>

			<hr />

			<div class="access-label">{m.configure_apps_origins_title()}</div>
			<div class="access-sub origins-summary">
				{#if automaticOrigins.length > 0 && customOrigins.length === 0 && customRedirectDomains.length === 0}
					{m.configure_apps_origins_auto_none()}
				{:else if automaticOrigins.length === 0 && customOrigins.length === 0 && customRedirectDomains.length === 0}
					{m.configure_apps_origins_none()}
				{:else}
					{m.configure_apps_origins_custom_summary({
						origins: customOrigins.length,
						domains: customRedirectDomains.length
					})}
				{/if}
			</div>
			<Link href={`${settingsHref}#origins`}>{m.configure_apps_manage_link()}</Link>

			<hr />

			<div class="access-label">{m.configure_apps_shown_in_launcher()}</div>
			{#if app.no_launcher}
				<div class="access-sub">{m.configure_apps_hidden_from_launcher()}</div>
			{:else if compatibleRoles.length > 0}
				<div class="chips role-chips">
					{#each compatibleRoles as role (role)}
						<Chip label={role} />
					{/each}
				</div>
			{:else}
				<div class="access-sub">{m.configure_apps_all_roles()}</div>
			{/if}
		</section>

		<section class="block lifecycle-card">
			<div class="card-head">
				<h2>{m.configure_apps_lifecycle_title()}</h2>
				<Badge variant={statusVariant} size="sm">{statusLabel}</Badge>
			</div>
			<p class="lifecycle-helper">{m.configure_apps_lifecycle_helper()}</p>
			<div class="lifecycle-actions">
				{#if status === 'draft'}
					<Can doctype="app.App" action="update">
						<Button
							variant="primary"
							size="sm"
							disabled={busy}
							onclick={() => onSetStatus('active')}
						>
							{#snippet iconLeft()}<Power size={13} strokeWidth={2} aria-hidden="true" />{/snippet}
							{m.configure_apps_activate()}
						</Button>
					</Can>
				{:else if status === 'active'}
					<Can doctype="app.App" action="update">
						<Button
							variant="secondary"
							size="sm"
							disabled={busy}
							onclick={() => onSetStatus('disabled')}
						>
							{#snippet iconLeft()}<PowerOff
									size={13}
									strokeWidth={2}
									aria-hidden="true"
								/>{/snippet}
							{m.configure_apps_disable_app_button()}
						</Button>
					</Can>
				{:else}
					<Can doctype="app.App" action="update">
						<Button
							variant="secondary"
							size="sm"
							disabled={busy}
							onclick={() => onSetStatus('active')}
						>
							{#snippet iconLeft()}<Power size={13} strokeWidth={2} aria-hidden="true" />{/snippet}
							{m.configure_apps_reenable()}
						</Button>
					</Can>
				{/if}
			</div>
		</section>
	</aside>
</div>

<style>
	.overview-grid {
		display: grid;
		grid-template-columns: minmax(0, 1fr) minmax(280px, 320px);
		gap: 24px;
		align-items: start;
	}

	.deployment-card {
		grid-column: 1;
		grid-row: 1;
	}

	.identity-card {
		grid-column: 1;
		grid-row: 2;
		padding-bottom: 8px;
	}

	.side {
		grid-column: 2;
		grid-row: 1 / span 2;
		display: flex;
		flex-direction: column;
		gap: 24px;
		min-width: 0;
	}

	section.block {
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: 16px;
		padding: 20px 24px;
		min-width: 0;
	}

	section.block > h2,
	.card-head h2 {
		margin: 0;
		font-family: var(--font-display);
		font-size: 15px;
		font-weight: 600;
		color: var(--text);
	}

	.card-head {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 12px;
		flex-wrap: wrap;
		margin-bottom: 14px;
	}

	.identity-card .card-head {
		margin-bottom: 4px;
	}

	.card-head-actions {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		flex-wrap: wrap;
	}

	.deploy-current {
		display: flex;
		gap: 14px;
		align-items: center;
		flex-wrap: wrap;
	}

	.rev-tile {
		width: 52px;
		height: 52px;
		border-radius: 12px;
		background: var(--warn-weak);
		color: var(--warn);
		display: flex;
		align-items: center;
		justify-content: center;
		font-size: 17px;
		font-weight: 500;
		flex-shrink: 0;
	}

	.deploy-main {
		flex: 1 1 240px;
		min-width: 0;
	}

	.deploy-title-row {
		display: flex;
		gap: 10px;
		align-items: center;
		flex-wrap: wrap;
	}

	.deploy-note {
		font-size: 15px;
		font-weight: 600;
		color: var(--text);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
		max-width: 32ch;
	}

	.deploy-meta {
		margin-top: 2px;
		color: var(--text-3);
		font-size: 13px;
		display: flex;
		gap: 6px;
		align-items: center;
		flex-wrap: wrap;
	}

	.deploy-empty {
		color: var(--text-3);
		font-size: 13px;
		margin: 0;
	}

	.cli-note {
		margin-top: 18px;
		padding: 12px 14px;
		font-size: 13px;
		line-height: 1.55;
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
		border-radius: var(--r);
	}

	.cli-note-link {
		font: inherit;
		color: var(--accent-ink);
		font-weight: 600;
		text-decoration: none;
		margin-left: 4px;
		background: none;
		border: none;
		padding: 0;
		cursor: pointer;
	}

	.cli-note-link:hover {
		text-decoration: underline;
	}

	.history {
		margin-top: 14px;
		border-top: 1px solid var(--border);
		padding-top: 10px;
		display: flex;
		flex-direction: column;
	}

	.history-title {
		font-size: 11px;
		font-weight: 600;
		text-transform: uppercase;
		letter-spacing: 0.04em;
		color: var(--text-3);
		margin-bottom: 6px;
	}

	.history-row {
		display: flex;
		align-items: center;
		gap: 10px;
		padding: 5px 0;
		flex-wrap: wrap;
	}

	.history-action {
		margin-left: auto;
	}

	dl {
		display: flex;
		flex-direction: column;
		margin: 0;
	}

	.row {
		display: flex;
		flex-wrap: wrap;
		gap: 4px 24px;
		padding: 11px 0;
		border-bottom: 1px solid var(--border);
		align-items: center;
	}

	.row:last-child {
		border-bottom: none;
	}

	dt {
		flex: 0 0 150px;
		font-size: 13px;
		color: var(--text-3);
	}

	dd {
		margin: 0;
		flex: 1 1 260px;
		min-width: 0;
		font-size: 13px;
		color: var(--text);
	}

	.mono {
		font-family: var(--font-mono);
		font-size: 13px;
	}

	.strong {
		font-weight: 500;
	}

	.muted {
		color: var(--text-3);
	}

	.client-id-row,
	.owner-row {
		display: flex;
		gap: 8px;
		align-items: center;
		min-width: 0;
	}

	.client-id {
		padding: 5px 10px;
		background: var(--surface-2);
		border-radius: 8px;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.access-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-3);
		letter-spacing: 0.04em;
		text-transform: uppercase;
	}

	.access-big {
		margin-top: 6px;
		font-size: 22px;
		font-weight: 700;
		letter-spacing: -0.01em;
	}

	.access-sub {
		color: var(--text-3);
		font-size: 13px;
		display: block;
		margin-top: 4px;
	}

	.origins-summary {
		margin-top: 6px;
		color: var(--text-2);
	}

	.chips {
		display: flex;
		gap: 6px;
		flex-wrap: wrap;
		margin-top: 10px;
	}

	.role-chips {
		margin-top: 8px;
	}

	.role-chips :global(.chip) {
		font-family: var(--font-mono);
		font-size: 12px;
	}

	hr {
		border: none;
		height: 1px;
		background: var(--border);
		margin: 18px 0;
	}

	.lifecycle-card .card-head {
		margin-bottom: 6px;
	}

	.lifecycle-helper {
		margin: 0 0 14px;
		color: var(--text-3);
		font-size: 13px;
	}

	.lifecycle-actions {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		flex-wrap: wrap;
	}

	@media (max-width: 860px) {
		.overview-grid {
			grid-template-columns: 1fr;
		}

		.deployment-card,
		.identity-card,
		.side {
			grid-column: 1;
			grid-row: auto;
		}
	}
</style>
