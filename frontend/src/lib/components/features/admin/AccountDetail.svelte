<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import {
		ArrowLeft,
		FileText,
		KeyRound,
		MonitorSmartphone,
		Activity,
		Pencil
	} from '@lucide/svelte';
	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import ChapterNav, { type Chapter } from '$lib/components/primitives/surfaces/ChapterNav.svelte';
	import { createChapterScroll } from '$lib/components/primitives/surfaces/chapterScroll.svelte.js';
	import RelativeTime from '$lib/components/primitives/data/RelativeTime.svelte';
	import DvtValue from '$lib/components/features/document-view/DvtValue.svelte';
	import AccountCredentialActions from './AccountCredentialActions.svelte';
	import AccountApiKeys from './AccountApiKeys.svelte';
	import AccountSessions from './AccountSessions.svelte';
	import AccountActivity from './AccountActivity.svelte';
	import {
		listAccountSessions,
		revokeAccountSession,
		revokeAccountSessions
	} from './AccountSessionsSource.js';
	import { listAccountActivity } from './accountActivity.js';
	import {
		listAccountApiKeys,
		createAccountApiKey,
		revokeAccountApiKey
	} from '$lib/iam/accountApiKeys.js';
	import { fieldDefFor } from '$lib/template-resolve';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { DocumentResponse } from '$lib/datasource/types.js';
	import type { AccountSession } from '../settings/SessionsSource.js';
	import type { DoctypeDef, FieldDef } from '$lib/doctype/types.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Account detail — the bespoke operator surface over one `iam.Account`.
	 *
	 * Rendered by two hosts: the Configure route
	 * (`/Configure/access/accounts/{id}`, inside the Configure shell) and the
	 * live show route (`/iam/Account/{id}`). It replaces the DVT-only show page
	 * for accounts with a chaptered surface: Identity, Credentials, Sessions,
	 * and Activity. The credential panel, the session list, and the activity
	 * timeline are the parts the DVT cannot express.
	 *
	 * The component is presentational over the loaded document; it fetches the
	 * sessions and the activity itself (both keyed on the account id). The host
	 * owns the route, the back/edit targets, and the post-action refresh.
	 */

	let {
		driver,
		def,
		doc,
		/** Back target for the header button. */
		backHref,
		/** Edit-form target. Defaults to the live edit form. */
		editHref,
		/** Called after a credential action so the host can refresh the document. */
		onchanged,
		/** Injectable session source — stories and tests pass mocks here. */
		listSessions = listAccountSessions,
		revokeSession = revokeAccountSession,
		revokeAllSessions = revokeAccountSessions,
		/** Injectable activity reader — stories and tests pass a stub here. */
		listEvents = listAccountActivity,
		/** Injectable service-account key source — stories and tests pass mocks here. */
		listAccountKeys = listAccountApiKeys,
		createAccountKey = createAccountApiKey,
		revokeAccountKey = revokeAccountApiKey
	}: {
		driver: DataDriver;
		def: DoctypeDef;
		doc: DocumentResponse<Record<string, unknown>>;
		backHref: string;
		editHref?: string;
		onchanged?: () => void | Promise<void>;
		listSessions?: typeof listAccountSessions;
		revokeSession?: typeof revokeAccountSession;
		revokeAllSessions?: typeof revokeAccountSessions;
		listEvents?: typeof listAccountActivity;
		listAccountKeys?: typeof listAccountApiKeys;
		createAccountKey?: typeof createAccountApiKey;
		revokeAccountKey?: typeof revokeAccountApiKey;
	} = $props();

	const accountId = $derived(doc.meta.id);
	const email = $derived(typeof doc.data.email === 'string' ? doc.data.email : null);
	const name = $derived(
		typeof doc.data.name === 'string' && doc.data.name ? doc.data.name : doc.meta.id
	);
	const status = $derived(typeof doc.data.status === 'string' ? doc.data.status : null);
	const serviceAccount = $derived(doc.data.service_account === true);
	const accountRoles = $derived(
		Array.isArray(doc.data.roles)
			? doc.data.roles.filter((r): r is string => typeof r === 'string')
			: []
	);
	const accountDefaultRole = $derived(
		typeof doc.data.default_role === 'string' ? doc.data.default_role : undefined
	);

	const resolvedEditHref = $derived(
		editHref ?? `/iam/Account/${encodeURIComponent(accountId)}/edit`
	);

	// ── Identity chapter ──────────────────────────────────────────────
	//
	// The scalar and reference fields the DVT `view` template shows, rendered
	// here as a definition list. `federated_identities` (an array of objects)
	// renders separately below — the value primitive does not shape it.
	const IDENTITY_KEYS = [
		'email',
		'name',
		'organizational_unit',
		'status',
		'service_account',
		'mfa_enabled',
		'must_change_pw',
		'roles',
		'default_role'
	] as const;

	const identityFields = $derived(
		IDENTITY_KEYS.map((key) => fieldDefFor(def, key)).filter((f): f is FieldDef => f !== undefined)
	);

	const federated = $derived(
		Array.isArray(doc.data.federated_identities)
			? (doc.data.federated_identities as Array<Record<string, unknown>>)
			: []
	);

	// ── Last active ───────────────────────────────────────────────────
	//
	// Derived from the sessions the Sessions chapter loads (max `last_used`).
	// The RFC-3339 UTC strings compare lexicographically.
	let lastActive = $state<string | null>(null);
	function handleSessions(sessions: AccountSession[]) {
		const times = sessions.map((s) => s.last_used).filter((t): t is string => Boolean(t));
		lastActive = times.length > 0 ? times.reduce((a, b) => (a > b ? a : b)) : null;
	}

	// ── Chapters ──────────────────────────────────────────────────────
	const chapters: Chapter[] = [
		{ id: 'identity', label: m.configure_identity_title(), icon: FileText },
		{ id: 'credentials', label: m.admin_credentials_title(), icon: KeyRound },
		{ id: 'sessions', label: m.account_sessions_title(), icon: MonitorSmartphone },
		{ id: 'activity', label: m.account_activity_title(), icon: Activity }
	];

	const chapterScroll = createChapterScroll({
		ids: () => chapters.map((c) => c.id),
		prefix: 'account-chapter'
	});

	let rootEl: HTMLElement | undefined = $state();

	$effect(() => {
		const el = rootEl;
		if (!el) return;
		return chapterScroll.watch(el);
	});
</script>

<div class="page">
	<PageHeader title={m.account_detail_heading({ name })} subtitle={email ?? accountId}>
		{#snippet actions()}
			<span class="last-active">
				<span class="last-active-label">{m.account_detail_last_active()}</span>
				{#if lastActive}
					<RelativeTime date={lastActive} />
				{:else}
					<span class="last-active-never">{m.account_detail_never_active()}</span>
				{/if}
			</span>
			<Button variant="ghost" size="sm" href={backHref}>
				{#snippet iconLeft()}
					<ArrowLeft size={13} strokeWidth={2} aria-hidden="true" />
				{/snippet}
				{m.account_detail_back_button()}
			</Button>
			<Can doctype="iam.Account" action="update">
				<Button variant="primary" size="sm" href={resolvedEditHref}>
					{#snippet iconLeft()}
						<Pencil size={13} strokeWidth={2} aria-hidden="true" />
					{/snippet}
					{m.common_edit()}
				</Button>
			</Can>
		{/snippet}
	</PageHeader>

	<div class="account-shell" bind:this={rootEl}>
		<div class="chapter-content">
			<section id="account-chapter-identity" class="group" aria-labelledby="identity-heading">
				<div class="group-head">
					<h2 id="identity-heading" class="group-heading">
						<FileText size={14} stroke-width={1.9} aria-hidden="true" />
						{m.configure_identity_title()}
					</h2>
					<p class="group-note">{m.account_detail_identity_subtitle()}</p>
				</div>
				<dl class="field-list">
					{#each identityFields as f (f.key)}
						<div class="field">
							<dt>{f.title ?? f.key}</dt>
							<dd>
								<DvtValue value={doc.data[f.key]} fieldType={f.type} fieldDef={f} {driver} />
							</dd>
						</div>
					{/each}
				</dl>
				{#if federated.length > 0}
					<div class="federated">
						<h3 class="federated-heading">
							{fieldDefFor(def, 'federated_identities')?.title ?? 'Federated Identities'}
						</h3>
						<ul class="federated-list">
							{#each federated as identity, i (i)}
								<li class="federated-row">
									<span class="federated-provider">{identity.provider ?? '—'}</span>
									<code class="federated-subject">{identity.subject ?? '—'}</code>
									{#if identity.linked_at}
										<span class="federated-linked">
											<RelativeTime date={String(identity.linked_at)} />
										</span>
									{/if}
								</li>
							{/each}
						</ul>
					</div>
				{/if}
			</section>

			<section id="account-chapter-credentials" class="group" aria-labelledby="credentials-heading">
				<div class="group-head">
					<h2 id="credentials-heading" class="group-heading">
						<KeyRound size={14} stroke-width={1.9} aria-hidden="true" />
						{m.admin_credentials_title()}
					</h2>
					<p class="group-note">
						{serviceAccount
							? m.account_detail_service_credentials_subtitle()
							: m.account_detail_credentials_subtitle()}
					</p>
				</div>
				{#if serviceAccount}
					<AccountApiKeys
						{accountId}
						roles={accountRoles}
						defaultRole={accountDefaultRole}
						{onchanged}
						listKeys={listAccountKeys}
						createKey={createAccountKey}
						revokeKey={revokeAccountKey}
					/>
				{:else}
					<AccountCredentialActions
						docId={accountId}
						{email}
						status={status ?? 'active'}
						{serviceAccount}
						showLabel={false}
						{onchanged}
					/>
				{/if}
			</section>

			<section id="account-chapter-sessions" class="group" aria-labelledby="sessions-heading">
				<div class="group-head">
					<h2 id="sessions-heading" class="group-heading">
						<MonitorSmartphone size={14} stroke-width={1.9} aria-hidden="true" />
						{m.account_sessions_title()}
					</h2>
					<p class="group-note">{m.account_detail_sessions_subtitle()}</p>
				</div>
				<AccountSessions
					{accountId}
					onsessions={handleSessions}
					{listSessions}
					{revokeSession}
					{revokeAllSessions}
				/>
			</section>

			<section id="account-chapter-activity" class="group" aria-labelledby="activity-heading">
				<div class="group-head">
					<h2 id="activity-heading" class="group-heading">
						<Activity size={14} stroke-width={1.9} aria-hidden="true" />
						{m.account_activity_title()}
					</h2>
					<p class="group-note">{m.account_activity_subtitle()}</p>
				</div>
				<AccountActivity {driver} {accountId} {listEvents} />
			</section>
		</div>

		<ChapterNav
			{chapters}
			activeId={chapterScroll.active}
			onNavigate={chapterScroll.scrollTo}
			label={m.account_sessions_title()}
		/>
	</div>
</div>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1200px;
		margin: 0 auto;
	}

	.last-active {
		display: inline-flex;
		align-items: baseline;
		gap: 6px;
		font-size: 12.5px;
		color: var(--text-2);
		margin-right: 4px;
	}

	.last-active-label {
		font-size: 10px;
		font-weight: 700;
		letter-spacing: 0.05em;
		text-transform: uppercase;
		color: var(--text-3);
	}

	.last-active-never {
		color: var(--text-3);
	}

	.account-shell {
		display: grid;
		grid-template-columns: minmax(0, 1fr) 200px;
		gap: 32px;
		align-items: start;
	}

	.chapter-content {
		display: flex;
		flex-direction: column;
		gap: 28px;
		min-width: 0;
	}

	.group {
		display: flex;
		flex-direction: column;
		gap: 14px;
		padding: 20px 22px;
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		background: var(--surface);
		scroll-margin-top: 20px;
	}

	.group-head {
		display: flex;
		flex-direction: column;
		gap: 4px;
	}

	.group-heading {
		display: flex;
		align-items: center;
		gap: 8px;
		margin: 0;
		font-size: 14px;
		font-weight: 600;
		color: var(--text);
	}

	.group-heading :global(svg) {
		color: var(--text-3);
	}

	.group-note {
		margin: 0;
		font-size: 12.5px;
		color: var(--text-3);
	}

	.field-list {
		display: grid;
		grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
		gap: 14px 24px;
		margin: 0;
	}

	.field {
		display: flex;
		flex-direction: column;
		gap: 3px;
		min-width: 0;
	}

	.field dt {
		font-size: 10px;
		font-weight: 700;
		letter-spacing: 0.05em;
		text-transform: uppercase;
		color: var(--text-3);
	}

	.field dd {
		margin: 0;
		font-size: 13px;
		color: var(--text);
		overflow-wrap: anywhere;
	}

	.federated {
		display: flex;
		flex-direction: column;
		gap: 8px;
		border-top: 1px solid var(--border);
		padding-top: 14px;
	}

	.federated-heading {
		margin: 0;
		font-size: 10px;
		font-weight: 700;
		letter-spacing: 0.05em;
		text-transform: uppercase;
		color: var(--text-3);
	}

	.federated-list {
		list-style: none;
		margin: 0;
		padding: 0;
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.federated-row {
		display: flex;
		align-items: baseline;
		gap: 12px;
		font-size: 12.5px;
	}

	.federated-provider {
		font-weight: 600;
		color: var(--text);
		min-width: 120px;
	}

	.federated-subject {
		font-family: var(--font-mono);
		font-size: 11.5px;
		color: var(--text-3);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.federated-linked {
		margin-left: auto;
		color: var(--text-3);
	}

	@media (max-width: 900px) {
		.account-shell {
			grid-template-columns: 1fr;
		}

		.account-shell > :global(.chapter-nav) {
			order: -1;
		}
	}
</style>
