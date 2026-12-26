<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { page } from '$app/state';
	import { goto, invalidateAll } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { SvelteMap } from 'svelte/reactivity';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import NewRoleDialog from '$lib/components/features/admin/NewRoleDialog.svelte';
	import { ChevronRight } from '@lucide/svelte';
	import { roleOptions } from '$lib/components/features/admin/rbacModel.js';
	import type { RoleContent, RoleTemplateContent, AccountContent } from '$lib/iam/content.js';
	import { DocumentDataDriver } from '$lib/datasource/DocumentDriver.js';
	import { toBannerError, errorMessage } from '$lib/datasource/bannerError.js';
	import { humanizeRoleName } from '$lib/authorization/roleMembership.js';
	import { onPermissionRefresh } from '$lib/authorization/permissionRefresh.svelte.js';
	import { can } from '$lib/permissions.svelte.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Roles list — the entry point to role administration.
	 *
	 * One row per `iam.Roles` document: humanized name, description, level,
	 * mode (composed / custom), and the member count derived from
	 * `iam.Account.roles` (a client-side pass — the list API has no
	 * array-contains filter; mirrors the backend Lua guard in
	 * `data/seeds/iam.Roles/script.lua`). Opening a row navigates to the
	 * role page, where identity, powers, grants, and members live on one
	 * surface.
	 *
	 * A legacy `?role={name}` deep link (the old editor-selection param)
	 * redirects to that role's page.
	 *
	 * Role creation starts here: `NewRoleDialog` (identity, then start from
	 * templates / empty / copy) and a success navigates to the new role's
	 * page. A role with members cannot be deleted — that guard lives on the
	 * role page next to the delete action.
	 */

	type RoleListItem = { data: RoleContent; meta: { id: string; mid: string } };
	type TemplateListItem = { data: RoleTemplateContent; meta: { id: string; mid: string } };
	type AccountListItem = { data: AccountContent; meta: { id: string } };

	let roles = $state<RoleListItem[]>([]);
	let templates = $state<TemplateListItem[]>([]);
	let memberCountByRoleId = new SvelteMap<string, number>();
	let loadError = $state<string | undefined>(undefined);
	let loaded = $state(false);
	let templatesDegraded = $state(false);
	const templatesReadable = $derived(can('iam.RoleTemplate', 'read'));

	let roleIdByName = new SvelteMap<string, string>();
	let newRoleOpen = $state(false);

	// Single shared driver for all reads on this page (roles + accounts +
	// templates). Same construction as `/Configure/domains`.
	const driver = new DocumentDataDriver('');

	let templatesSeq = 0;

	// The template list degrades: its failure must not reject the shared
	// Promise.all and lock the page out (F04-N1). A rejection resolves to
	// `null` instead of throwing.
	function fetchTemplates() {
		return driver
			.domain('iam')
			.doctype('RoleTemplate')
			.list({ items: 500 })
			.catch(() => null);
	}

	function applyTemplates(templatesRes: Awaited<ReturnType<typeof fetchTemplates>>) {
		if (templatesRes) {
			templates = templatesRes.data as unknown as TemplateListItem[];
			templatesDegraded = false;
		} else {
			// Degraded: an empty template set is safe — the new-role dialog
			// hides the composed start when the list is empty. The banner
			// names the missing grant so the state is never mistaken for
			// real data.
			templates = [];
			templatesDegraded = true;
		}
	}

	// Reload only the templates, for the new-role dialog's open path. A
	// sequence guard drops a stale response when a newer load starts (a page
	// reload or a second open).
	async function refreshTemplates() {
		const seq = ++templatesSeq;
		const res = await fetchTemplates();
		if (seq !== templatesSeq) return;
		applyTemplates(res);
	}

	async function loadAll() {
		try {
			// The fetch runs concurrently; a rejection resolves to `null`.
			const templatesSeqAtLoad = ++templatesSeq;
			const templatesAttempt = fetchTemplates();
			const [rolesRes, accountsRes, templatesRes] = await Promise.all([
				driver.domain('iam').doctype('Roles').list({ items: 500 }),
				driver.domain('iam').doctype('Account').list({ items: 10000 }),
				templatesAttempt
			]);

			const roleItems = rolesRes.data as unknown as RoleListItem[];
			roles = roleItems;
			roleIdByName.clear();
			for (const r of roleItems) roleIdByName.set(String(r.data.name ?? ''), r.meta.id);

			if (templatesSeqAtLoad === templatesSeq) applyTemplates(templatesRes);

			// Member count per role: scan every account's `roles` array for the
			// role's document id, then key the count by role `name`. Replaced in
			// place — the SvelteMap is read from the row template.
			const idToName = new Map<string, string>();
			for (const r of roleItems) idToName.set(r.meta.id, String(r.data.name ?? ''));
			memberCountByRoleId.clear();
			for (const acc of accountsRes.data as AccountListItem[]) {
				const arr = acc.data?.roles;
				if (!Array.isArray(arr)) continue;
				for (const rid of arr) {
					if (typeof rid !== 'string') continue;
					const name = idToName.get(rid);
					if (name) memberCountByRoleId.set(name, (memberCountByRoleId.get(name) ?? 0) + 1);
				}
			}

			loadError = undefined;
		} catch (err) {
			loadError = errorMessage(err);
		} finally {
			loaded = true;
		}
	}

	$effect(() => {
		// Re-fetch when (re)entering the configure subtree.
		void page.url.pathname;
		loadAll();
	});

	// Legacy deep link: `?role={name}` selected a role in the former
	// list-page editor. Route it to the role's own page.
	$effect(() => {
		const legacy = page.url.searchParams.get('role');
		if (!legacy) return;
		goto(resolve('/Configure/access/roles/[id]', { id: `iam.Roles.${legacy}` }), {
			replaceState: true
		});
	});

	// Reload roles on permission refresh (matches the configure layout).
	onPermissionRefresh(() => {
		void loadAll();
		invalidateAll();
	});

	// The start-mode the new-role dialog's step 2 collects: follow templates
	// (composed), start empty (custom), or copy an existing role (custom).
	type RoleStart =
		| { mode: 'templates'; refs: string[] }
		| { mode: 'empty' }
		| { mode: 'copy'; sourceRole: string };

	// Create a new role document. A composed start sends `template_refs` only
	// (the server merges the templates into the rights); `empty` seeds the
	// fail-closed default tags; `copy` clones the source role's rights. The
	// required level arrives validated from the dialog (integer 0–100).
	async function createRole(
		name: string,
		description: string,
		level: number,
		start: RoleStart
	): Promise<string | { message: string; details: string[] } | null> {
		try {
			const content: Record<string, unknown> = { name, level };
			if (description) content.description = description;
			if (start.mode === 'templates') {
				content.template_refs = start.refs;
			} else if (start.mode === 'copy') {
				const sourceId = roleIdByName.get(start.sourceRole);
				if (!sourceId)
					throw new Error(
						m.configure_roles_save_missing({ name: humanizeRoleName(start.sourceRole) })
					);
				const res = await driver.domain('iam').doctype('Roles').doc(sourceId).show();
				const data = res.data as { permissions?: unknown[]; visible_tags?: unknown };
				content.permissions = Array.isArray(data.permissions) ? data.permissions : [];
				content.visible_tags = data.visible_tags ?? { '*.*': ['default'] };
			} else {
				content.permissions = [];
				content.visible_tags = { '*.*': ['default'] };
			}
			await driver.domain('iam').doctype('Roles').create(content);
			await loadAll();
			await goto(resolve('/Configure/access/roles/[id]', { id: `iam.Roles.${name}` }));
			return null;
		} catch (err) {
			const banner = toBannerError(err);
			return banner.details.length > 0 ? banner : banner.message;
		}
	}

	function memberCountOf(role: RoleListItem): number {
		return memberCountByRoleId.get(String(role.data.name ?? '')) ?? 0;
	}

	function isComposed(role: RoleListItem): boolean {
		return (role.data.template_refs?.length ?? 0) > 0;
	}

	const sortedRoles = $derived(
		[...roles].sort((a, b) =>
			humanizeRoleName(String(a.data.name ?? '')).localeCompare(
				humanizeRoleName(String(b.data.name ?? ''))
			)
		)
	);
</script>

<svelte:head>
	<title>{m.configure_roles_page_title()}</title>
</svelte:head>

<div class="page">
	<PageHeader title={m.configure_roles_title()} subtitle={m.configure_roles_subtitle()}>
		{#snippet actions()}
			<Button variant="primary" size="sm" onclick={() => (newRoleOpen = true)}>
				{m.admin_new_role()}
			</Button>
			{#if templatesReadable}
				<Button variant="ghost" size="sm" href={resolve('/Configure/access/templates')}>
					{m.configure_templates_nav_link()}
				</Button>
			{/if}
		{/snippet}
	</PageHeader>

	{#if loadError}
		<AlertBanner message={loadError} dismissable onDismiss={() => (loadError = undefined)} />
	{/if}

	{#if loaded && templatesDegraded}
		<AlertBanner
			variant="warn"
			message={templatesReadable
				? m.configure_roles_templates_unavailable()
				: m.configure_roles_templates_denied()}
		/>
	{/if}

	{#if !loaded}
		<p class="status">{m.configure_roles_loading()}</p>
	{:else if sortedRoles.length === 0}
		<p class="status">{m.configure_roles_empty()}</p>
	{:else}
		<div class="role-table" role="list">
			<div class="row head" aria-hidden="true">
				<span class="cell-name">{m.common_role()}</span>
				<span class="cell-level">{m.configure_roles_level_column()}</span>
				<span class="cell-mode">{m.configure_roles_mode_column()}</span>
				<span class="cell-members">{m.configure_role_members_tab()}</span>
				<span class="cell-open"></span>
			</div>
			{#each sortedRoles as role (role.meta.id)}
				<a class="row" href={resolve('/Configure/access/roles/[id]', { id: role.meta.id })}>
					<span class="cell-name">
						<span class="name">{humanizeRoleName(String(role.data.name ?? ''))}</span>
						{#if role.data.description}
							<span class="desc">{role.data.description}</span>
						{/if}
					</span>
					<span class="cell-level">{role.data.level}</span>
					<span class="cell-mode">
						<span class="badge" class:composed={isComposed(role)}>
							{isComposed(role) ? m.rbac_mode_composed() : m.rbac_mode_custom()}
						</span>
					</span>
					<span class="cell-members">
						{memberCountOf(role)}
						{memberCountOf(role) === 1 ? m.admin_member_singular() : m.admin_member_plural()}
					</span>
					<span class="cell-open">
						<ChevronRight size={14} strokeWidth={2} aria-hidden="true" />
					</span>
				</a>
			{/each}
		</div>
	{/if}

	<!-- The copy start reuses the editor picker's rows (roleOptions:
		humanized labels, nameless entries dropped, sorted). -->
	<NewRoleDialog
		bind:open={newRoleOpen}
		oncreate={createRole}
		onopen={refreshTemplates}
		templates={templates.map((t) => ({
			name: String(t.data.name ?? ''),
			label: t.data.label?.trim() || String(t.data.name ?? ''),
			description: t.data.description,
			source: t.data.source ?? null,
			rightsCount: Array.isArray(t.data.permissions) ? t.data.permissions.length : 0,
			content: t.data
		}))}
		roles={roleOptions(roles).map((o) => ({ name: o.value, label: o.label }))}
	/>
</div>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1100px;
		margin: 0 auto;
	}
	.status {
		font-size: 13px;
		color: var(--text-3);
	}
	.role-table {
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		overflow: hidden;
	}
	.row {
		display: grid;
		grid-template-columns: minmax(0, 1fr) 90px 130px 110px 28px;
		align-items: center;
		gap: 12px;
		padding: 10px 16px;
		border-bottom: 1px solid var(--border);
		text-decoration: none;
	}
	.row:last-child {
		border-bottom: none;
	}
	.row.head {
		font-size: 11.5px;
		font-weight: 600;
		text-transform: uppercase;
		letter-spacing: 0.04em;
		color: var(--text-3);
		background: var(--surface-2);
	}
	a.row {
		color: inherit;
	}
	a.row:hover {
		background: var(--surface-2);
	}
	.cell-name {
		display: flex;
		flex-direction: column;
		gap: 1px;
		min-width: 0;
	}
	.name {
		font-size: 13.5px;
		font-weight: 600;
		color: var(--text);
	}
	.desc {
		font-size: 12px;
		color: var(--text-3);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.cell-level {
		font-family: var(--font-mono);
		font-size: 12.5px;
		color: var(--text-2);
	}
	.cell-mode {
		display: flex;
	}
	.badge {
		font-size: 12px;
		font-weight: 600;
		border-radius: var(--r-pill, 999px);
		padding: 2px 10px;
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
		white-space: nowrap;
	}
	.badge.composed {
		color: var(--accent-ink);
		background: var(--accent-weak);
		border: 1px solid color-mix(in srgb, var(--accent-ink) 30%, transparent);
	}
	.cell-members {
		font-size: 12.5px;
		color: var(--text-2);
		white-space: nowrap;
	}
	.cell-open {
		display: flex;
		justify-content: flex-end;
		color: var(--text-3);
	}
</style>
