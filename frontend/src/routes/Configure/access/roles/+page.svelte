<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { page } from '$app/state';
	import { goto, invalidateAll } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { untrack } from 'svelte';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import RbacEditor from '$lib/components/features/admin/RbacEditor.svelte';
	import NewRoleDialog from '$lib/components/features/admin/NewRoleDialog.svelte';
	import {
		roleOptions,
		type RoleContent,
		type PermissionRaw
	} from '$lib/components/features/admin/rbacModel.js';
	import type { VisibleTagsMap, VisibleTagsPatch } from '$lib/iam/roleTags.js';
	import { DocumentDataDriver } from '$lib/datasource/DocumentDriver.js';
	import { DoctypeRegistry } from '$lib/datasource/DoctypeRegistry.js';
	import { toBannerError, errorMessage } from '$lib/datasource/bannerError.js';
	import { humanizeRoleName } from '$lib/authorization/roleMembership.js';
	import type { AccountContent, RoleTemplateContent } from '$lib/iam/content.js';
	import { onPermissionRefresh } from '$lib/authorization/permissionRefresh.svelte.js';
	import { can } from '$lib/permissions.svelte.js';
	import { SvelteMap } from 'svelte/reactivity';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Roles list — application-global role declarations.
	 *
	 * Roles are app-global (not domain-scoped); each role has Members
	 * (user-to-role) and Grants (per-domain doctype access). The roles
	 * list page hosts the RBAC editor: it picks a role, then edits that
	 * role's per-doctype permissions against the live doctype registry.
	 *
	 * A role is composed (follows role templates — the server materializes
	 * its rights) or custom (hand-authored rights). The editor's save
	 * carries the right payload per mode: `template_refs` for a composed
	 * save, `permissions` + `visible_tags` for a custom save (which the
	 * backend turns into a detach). `saveRole` issues the matching update.
	 *
	 * The selected role is reflected in the `?role=` query param so the
	 * choice is shareable, deep-linkable, and survives reload and
	 * back/forward navigation.
	 *
	 * Draft domains and their doctypes are excluded from the editor: a
	 * draft's doctype shape is not authoritative until published, so
	 * granting permissions against it would be misleading. The member
	 * count per role is computed from `iam.Account.roles` (array membership).
	 */

	type RoleListItem = { data: RoleContent; meta: { id: string; mid: string } };
	type TemplateListItem = { data: RoleTemplateContent; meta: { id: string; mid: string } };
	type AccountListItem = { data: AccountContent; meta: { id: string } };

	let registry = $state<Map<string, Record<string, unknown>>>(new Map());
	let roles = $state<RoleListItem[]>([]);
	let templates = $state<TemplateListItem[]>([]);
	let domains = $state<{ id: string; data: Record<string, unknown> }[]>([]);
	let memberCountByRoleId = $state<Map<string, number>>(new Map());
	let accountNames = $state<Map<string, string>>(new Map());
	let loadError = $state<string | undefined>(undefined);
	let loaded = $state(false);

	// True when the `iam.RoleTemplate` list could not be loaded — a missing
	// `read iam.RoleTemplate` grant (403) or a transient failure. The page
	// stays usable: the editor renders with an empty template set and the
	// banner below names the gap (F04-N1 — the template list must not lock
	// the whole page out).
	let templatesDegraded = $state(false);

	// The UI hint for the template read grant. `can()` names the missing
	// grant in the degraded banner and hides the Templates nav link; the
	// fetch result stays the ground truth.
	const templatesReadable = $derived(can('iam.RoleTemplate', 'read'));

	// role `name` → document `meta.id`, so save/create/delete can target the
	// right `iam.Roles` document. Rebuilt on every load.
	let roleIdByName = $state<Map<string, string>>(new Map());

	// Template `name` → current `meta.mid` — the editor compares it against
	// a custom role's `derived_from.revisions` for the "changed since" warn.
	let templateMidByName = $state<Map<string, string>>(new Map());

	// Selected role id (the role `name`). Seeded from `?role=` on mount;
	// updated by the editor's role picker when the user changes selection.
	// The URL-sync effect below reflects the choice into the address bar.
	let selectedRoleId = $state<string>(page.url.searchParams.get('role') ?? '');

	// Per-role assignment-page URL. The role document id is the qualified form
	// `iam.Roles.<name>`, matching the values stored on `iam.Account.roles`.
	// The assignments page reads `?mode=role&role=` from the URL, so a bare
	// `/assignments` would land unscoped — without a selection the link goes
	// to the unscoped page and the user picks there.
	const assignmentsRoute = $derived(
		selectedRoleId
			? resolve(
					`/Configure/access/assignments?mode=role&role=${encodeURIComponent(`iam.Roles.${selectedRoleId}`)}`
				)
			: resolve('/Configure/access/assignments')
	);

	// New-role dialog open state.
	let newRoleOpen = $state(false);

	// Single shared driver for all reads on this page (registry + roles +
	// domains + accounts). Same construction as `/Configure/domains`.
	const driver = new DocumentDataDriver('');

	async function loadAll() {
		try {
			// The template list degrades: its failure must not reject the shared
			// Promise.all and lock the page out (F04-N1). The fetch runs
			// concurrently; a rejection resolves to `null` instead of throwing.
			const templatesAttempt = driver
				.domain('iam')
				.doctype('RoleTemplate')
				.list({ items: 500 })
				.catch(() => null);
			const [reg, rolesRes, domainsRes, accountsRes, templatesRes] = await Promise.all([
				DoctypeRegistry.cached(driver),
				driver.domain('iam').doctype('Roles').list({ items: 500 }),
				driver.domain('core').doctype('Domain').list({ items: 500 }),
				driver.domain('iam').doctype('Account').list({ items: 10000 }),
				templatesAttempt
			]);

			// Exclude draft domains — their doctype shapes are not authoritative
			// until published. Keep both the domain cards and their doctypes out.
			const publishedDomains = domainsRes.data.filter((item) => item.data.draft !== true);
			const publishedDomainIds = new Set(publishedDomains.map((item) => item.meta.id));

			const filteredRegistry = untrack(() => new SvelteMap<string, Record<string, unknown>>());
			for (const [qualified, def] of reg.doctypeDefinitions) {
				const dot = qualified.indexOf('.');
				const domain = dot === -1 ? '' : qualified.slice(0, dot);
				if (publishedDomainIds.has(domain)) untrack(() => filteredRegistry.set(qualified, def));
			}

			registry = filteredRegistry;
			roles = rolesRes.data as unknown as RoleListItem[];
			if (templatesRes) {
				templates = templatesRes.data as unknown as TemplateListItem[];
				templateMidByName = new Map(
					templatesRes.data.map((item) => [String(item.data.name ?? ''), item.meta.mid])
				);
				templatesDegraded = false;
			} else {
				// Degraded: an empty template set is safe — the editor only
				// iterates the array, and the new-role dialog hides the
				// composed start when the list is empty. The banner names the
				// missing grant so the state is never mistaken for real data.
				templates = [];
				templateMidByName = new Map();
				templatesDegraded = true;
			}
			roleIdByName = new Map(
				rolesRes.data.map((item) => [String(item.data.name ?? ''), item.meta.id])
			);
			domains = publishedDomains.map((item) => ({ id: item.meta.id, data: item.data }));

			// Member count per role: scan every account's `roles` array for the
			// role's document id, then key the count by role `name` (the editor and
			// picker operate on names). There is no array-contains filter on the
			// list API, so this is a client-side pass (mirrors the backend Lua
			// guard in data/seeds/iam.Roles/script.lua). The account id → name
			// map feeds the "detached by" provenance.
			const idToName = untrack(() => new SvelteMap<string, string>());
			for (const [name, id] of roleIdByName) idToName.set(id, name);
			const counts = untrack(() => new SvelteMap<string, number>());
			const accNames = untrack(() => new SvelteMap<string, string>());
			for (const acc of accountsRes.data as AccountListItem[]) {
				untrack(() =>
					accNames.set(acc.meta.id, String(acc.data.name ?? acc.data.email ?? acc.meta.id))
				);
				const arr = acc.data?.roles;
				if (!Array.isArray(arr)) continue;
				for (const rid of arr) {
					if (typeof rid !== 'string') continue;
					const name = idToName.get(rid);
					if (name) untrack(() => counts.set(name, (counts.get(name) ?? 0) + 1));
				}
			}
			memberCountByRoleId = counts;
			accountNames = accNames;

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

	// Reflect the selected role into the URL `?role=` param. The picker is
	// a filter, not a navigation, so it uses `replaceState` (no history spam).
	// The param is cleared when nothing is selected so the URL stays tidy.
	// Deep-linkable: a shared/reloaded URL restores the selection on mount.
	$effect(() => {
		const current = page.url.searchParams.get('role') ?? '';
		if (current === selectedRoleId) return;
		const search = selectedRoleId ? `?role=${encodeURIComponent(selectedRoleId)}` : '';
		goto(resolve(`/Configure/access/roles${search}`), { replaceState: true, noScroll: true });
	});

	// Reload roles on permission refresh (matches the configure layout).
	onPermissionRefresh(() => {
		void loadAll();
		invalidateAll();
	});

	// Persist the editor's write back to the `iam.Roles` document. The payload
	// is partial by mode: `template_refs` (composed save — the server re-merges
	// the templates and fans out) or `permissions` + `visible_tags` (custom
	// save — a composed role detaches server-side). The editor's dirty flag
	// clears once the refreshed `roles` prop lands.
	async function saveRole(
		roleName: string,
		payload: {
			template_refs?: string[];
			permissions?: PermissionRaw[];
			visible_tags?: VisibleTagsPatch;
		}
	): Promise<void> {
		const docId = roleIdByName.get(roleName);
		if (!docId)
			throw new Error(m.configure_roles_save_missing({ name: humanizeRoleName(roleName) }));
		await driver.domain('iam').doctype('Roles').doc(docId).update(payload);
		// Refresh roles so the editor's saved snapshot matches the working copy.
		await loadAll();
		await invalidateAll();
	}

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
			selectedRoleId = name;
			return null;
		} catch (err) {
			const banner = toBannerError(err);
			return banner.details.length > 0 ? banner : banner.message;
		}
	}

	// Delete the named role. The backend Lua guard refuses when any account
	// still holds the role (data/seeds/iam.Roles/script.lua); the editor also
	// disables the button when `memberCount > 0`, but the server-side check is
	// the source of truth.
	async function deleteRole(roleName: string): Promise<void> {
		const docId = roleIdByName.get(roleName);
		if (!docId)
			throw new Error(m.configure_roles_delete_missing({ name: humanizeRoleName(roleName) }));
		await driver.domain('iam').doctype('Roles').doc(docId).delete();
		if (selectedRoleId === roleName) selectedRoleId = '';
		await loadAll();
		await invalidateAll();
	}

	// Save the current custom role's rights as a new template. Creates the
	// `iam.RoleTemplate` document from the working copy; `follow` additionally
	// writes `template_refs` on the role, which turns it composed.
	async function saveAsTemplate(
		payload: { name: string; label: string; description: string; follow: boolean },
		rights: { permissions: PermissionRaw[]; visible_tags: VisibleTagsMap }
	): Promise<string | { message: string; details: string[] } | null> {
		try {
			await driver.domain('iam').doctype('RoleTemplate').create({
				name: payload.name,
				label: payload.label,
				description: payload.description,
				permissions: rights.permissions,
				visible_tags: rights.visible_tags
			});
			if (payload.follow && selectedRoleId) {
				const docId = roleIdByName.get(selectedRoleId);
				if (docId) {
					await driver
						.domain('iam')
						.doctype('Roles')
						.doc(docId)
						.update({
							template_refs: [payload.name]
						});
				}
			}
			await loadAll();
			await invalidateAll();
			return null;
		} catch (err) {
			const banner = toBannerError(err);
			return banner.details.length > 0 ? banner : banner.message;
		}
	}
</script>

<svelte:head>
	<title>{m.configure_roles_page_title()}</title>
</svelte:head>

<div class="page">
	<PageHeader title={m.configure_roles_title()} subtitle={m.configure_roles_subtitle()}>
		{#snippet actions()}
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
	{:else if registry.size > 0}
		<RbacEditor
			{registry}
			{roles}
			{domains}
			{templates}
			{templateMidByName}
			{accountNames}
			templatesUnavailable={templatesDegraded}
			bind:selectedRoleId
			onsave={saveRole}
			onnew={() => (newRoleOpen = true)}
			ondelete={deleteRole}
			onsavetemplate={saveAsTemplate}
			memberCountByRoleName={memberCountByRoleId}
			{assignmentsRoute}
		/>
	{:else}
		<p class="status">{m.configure_roles_no_registry()}</p>
	{/if}

	<!-- The copy start reuses the editor picker's rows (roleOptions:
		humanized labels, nameless entries dropped, sorted). -->
	<NewRoleDialog
		bind:open={newRoleOpen}
		oncreate={createRole}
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
</style>
