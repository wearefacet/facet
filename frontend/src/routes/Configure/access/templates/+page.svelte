<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { page } from '$app/state';
	import { goto, invalidateAll } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { untrack } from 'svelte';
	import { SvelteMap } from 'svelte/reactivity';
	import { Plus } from '@lucide/svelte';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import TemplateEditor from '$lib/components/features/admin/TemplateEditor.svelte';
	import NewTemplateDialog from '$lib/components/features/admin/NewTemplateDialog.svelte';
	import TemplateImpactDialog from '$lib/components/features/admin/TemplateImpactDialog.svelte';
	import TemplateDeleteDialog from '$lib/components/features/admin/TemplateDeleteDialog.svelte';
	import {
		templateDotColor,
		templateRemovalWrite
	} from '$lib/components/features/admin/roleTemplates.js';
	import type { RoleTemplateContent, RoleContent, AccountContent } from '$lib/iam/content.js';
	import { fetchTemplateImpact, type TemplateImpact } from '$lib/iam/roleTemplateApi.js';
	import { DocumentDataDriver } from '$lib/datasource/DocumentDriver.js';
	import { DoctypeRegistry } from '$lib/datasource/DoctypeRegistry.js';
	import { toBannerError, errorMessage } from '$lib/datasource/bannerError.js';
	import { roleDocIdToName } from '$lib/authorization/roleMembership.js';
	import { onPermissionRefresh } from '$lib/authorization/permissionRefresh.svelte.js';
	import { confirm } from '$lib/confirm.svelte';
	import { defaultVisibleTags, type VisibleTagsPatch } from '$lib/iam/roleTags.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Role templates — the reusable right sets a composed role follows.
	 *
	 * Templates are app-global (not domain-bound); a marketplace package
	 * can ship them (recorded as the template's `source`). This page lists
	 * them and hosts the template editor; saving a template that live roles
	 * follow previews the impact first (the backend dry-run) and the save
	 * propagation re-merges every referencing role in one transaction.
	 *
	 * Deleting a referenced template requires a resolution — detach every
	 * referencing role (they keep their current rights, `template_refs: []`)
	 * or remove the template from them: refs that remain go out as the
	 * `template_refs` write (the server re-merges from them), and a role
	 * with no ref left gets the empty merge as an explicit rights write.
	 * All plain role writes, issued before the delete.
	 */

	type TemplateItem = { data: RoleTemplateContent; meta: { id: string; mid?: string } };
	type RoleListItem = { data: RoleContent; meta: { id: string } };
	type AccountListItem = { data: AccountContent };

	let registry = $state<Map<string, Record<string, unknown>>>(new Map());
	let templates = $state<TemplateItem[]>([]);
	let roles = $state<RoleListItem[]>([]);
	let domains = $state<{ id: string; data: Record<string, unknown> }[]>([]);
	let loadError = $state<string | undefined>(undefined);
	let loaded = $state(false);

	// Template `name` → document id, so save/delete target the right doc.
	// The loaders replace each map wholesale, so these stay `let`; SvelteMap
	// is reactive on its own, without a `$state` wrapper.
	let templateIdByName = new SvelteMap<string, string>();
	// Member counts per role document id (`iam.Account.roles` holds ids).
	let memberCountByRoleId = new SvelteMap<string, number>();

	// Selected template name (seeded from `?template=`, kept shareable).
	let selectedName = $state<string>(page.url.searchParams.get('template') ?? '');

	// Per-referencing-role member counts for the delete dialog.
	const referencingRoles = $derived.by(() => {
		const name = selectedName;
		if (!name) return [];
		return roles
			.filter((r) => (r.data.template_refs ?? []).includes(name))
			.map((r) => ({
				name: `iam.Roles.${r.data.name ?? ''}`,
				members: memberCountByRoleId.get(r.meta.id) ?? 0
			}));
	});

	const selectedTemplate = $derived(
		templates.find((t) => (t.data.name ?? '') === selectedName) ?? null
	);

	const driver = new DocumentDataDriver('');

	async function loadAll() {
		try {
			const [reg, templatesRes, rolesRes, domainsRes, accountsRes] = await Promise.all([
				DoctypeRegistry.cached(driver),
				driver.domain('iam').doctype('RoleTemplate').list({ items: 500 }),
				driver.domain('iam').doctype('Roles').list({ items: 500 }),
				driver.domain('core').doctype('Domain').list({ items: 500 }),
				driver.domain('iam').doctype('Account').list({ items: 10000 })
			]);

			const publishedDomains = domainsRes.data.filter((item) => item.data.draft !== true);
			const publishedDomainIds = new Set(publishedDomains.map((item) => item.meta.id));
			const filteredRegistry = untrack(() => new SvelteMap<string, Record<string, unknown>>());
			for (const [qualified, def] of reg.doctypeDefinitions) {
				const dot = qualified.indexOf('.');
				const domain = dot === -1 ? '' : qualified.slice(0, dot);
				if (publishedDomainIds.has(domain)) untrack(() => filteredRegistry.set(qualified, def));
			}
			registry = filteredRegistry;
			domains = publishedDomains.map((item) => ({ id: item.meta.id, data: item.data }));

			templates = templatesRes.data as unknown as TemplateItem[];
			roles = rolesRes.data as unknown as RoleListItem[];
			templateIdByName = new SvelteMap(
				templatesRes.data.map((item) => [String(item.data.name ?? ''), item.meta.id])
			);

			// Member counts, keyed by role document id (same client-side pass
			// as the roles page — no array-contains filter on the list API).
			const counts = untrack(() => new SvelteMap<string, number>());
			for (const acc of accountsRes.data as AccountListItem[]) {
				const arr = acc.data?.roles;
				if (!Array.isArray(arr)) continue;
				for (const rid of arr) {
					if (typeof rid !== 'string') continue;
					untrack(() => counts.set(rid, (counts.get(rid) ?? 0) + 1));
				}
			}
			memberCountByRoleId = counts;

			loadError = undefined;
		} catch (err) {
			loadError = errorMessage(err);
		} finally {
			loaded = true;
		}
	}

	$effect(() => {
		void page.url.pathname;
		loadAll();
	});

	// Reflect the selected template into the URL `?template=` param.
	$effect(() => {
		const current = page.url.searchParams.get('template') ?? '';
		if (current === selectedName) return;
		const search = selectedName ? `?template=${encodeURIComponent(selectedName)}` : '';
		goto(resolve(`/Configure/access/templates${search}`), { replaceState: true, noScroll: true });
	});

	onPermissionRefresh(() => {
		void loadAll();
		invalidateAll();
	});

	// ── Row helpers ───────────────────────────────────────────────────────
	function rightsCount(t: TemplateItem): number {
		return Array.isArray(t.data.permissions) ? t.data.permissions.length : 0;
	}

	function usedByCount(name: string): number {
		return roles.filter((r) => (r.data.template_refs ?? []).includes(name)).length;
	}

	function membersOf(name: string): number {
		return roles
			.filter((r) => (r.data.template_refs ?? []).includes(name))
			.reduce((acc, r) => acc + (memberCountByRoleId.get(r.meta.id) ?? 0), 0);
	}

	function sourceOf(t: TemplateItem): string | null {
		return t.data.source?.package ?? null;
	}

	// ── Unsaved-edits gate (the editor arms its own; nothing extra here) ──
	// The editor's gate covers tab navigation away from this page.

	// ── Save: impact preview when the template is in use ──────────────
	// Used templates dry-run first: the editor's save stays open (deferred)
	// until the impact dialog confirms (then the write lands and the editor
	// re-baselines) or cancels (resolve `false` — the editor keeps the
	// working copy dirty, nothing was written).
	let saving = $state(false);
	let actionError = $state<string | undefined>(undefined);
	let actionDetails = $state<string[]>([]);
	let impactOpen = $state(false);
	let impact = $state<TemplateImpact | null>(null);
	let pendingSave: {
		label: string;
		description: string;
		permissions: unknown[];
		visible_tags: VisibleTagsPatch;
	} | null = $state(null);
	let deferred: { resolve: (v: boolean | void) => void; reject: (err: unknown) => void } | null =
		$state(null);

	async function saveTemplate(
		templateName: string,
		payload: {
			label: string;
			description: string;
			permissions: unknown[];
			visible_tags: VisibleTagsPatch;
		}
	): Promise<boolean | void> {
		if (usedByCount(templateName) > 0) {
			pendingSave = payload;
			saving = true;
			try {
				impact = await fetchTemplateImpact(templateName, {
					permissions: payload.permissions,
					visible_tags: payload.visible_tags
				});
				impactOpen = true;
			} catch (err) {
				pendingSave = null;
				const banner = toBannerError(err);
				actionError = banner.message;
				actionDetails = banner.details;
				return false;
			} finally {
				saving = false;
			}
			return new Promise<boolean | void>((resolve, reject) => {
				deferred = { resolve, reject };
			});
		}
		await writeTemplate(templateName, payload);
	}

	async function writeTemplate(
		templateName: string,
		payload: {
			label: string;
			description: string;
			permissions: unknown[];
			visible_tags: VisibleTagsPatch;
		}
	): Promise<void> {
		const docId = templateIdByName.get(templateName);
		if (!docId) throw new Error(m.configure_templates_missing({ name: templateName }));
		await driver.domain('iam').doctype('RoleTemplate').doc(docId).update({
			label: payload.label,
			description: payload.description,
			permissions: payload.permissions,
			visible_tags: payload.visible_tags
		});
		await loadAll();
		await invalidateAll();
	}

	async function confirmImpact() {
		if (!pendingSave || !selectedName || !deferred) return;
		const d = deferred;
		deferred = null;
		saving = true;
		actionError = undefined;
		try {
			await writeTemplate(selectedName, pendingSave);
			impactOpen = false;
			pendingSave = null;
			impact = null;
			d.resolve();
		} catch (err) {
			impactOpen = false;
			pendingSave = null;
			impact = null;
			const banner = toBannerError(err);
			actionError = banner.message;
			actionDetails = banner.details;
			d.resolve(false);
		} finally {
			saving = false;
		}
	}

	// A closed impact dialog with a pending deferred save is a cancel —
	// resolve `false` so the editor keeps its working copy (nothing wrote).
	$effect(() => {
		if (!impactOpen && deferred) {
			const d = deferred;
			deferred = null;
			pendingSave = null;
			impact = null;
			d.resolve(false);
		}
	});

	// ── Delete: resolve in-use templates through the two-choice dialog ────
	let deleteOpen = $state(false);
	let deleting = $state(false);

	async function handleDeleteRequest(templateName: string): Promise<void> {
		const refs = referencingRolesFor(templateName);
		if (refs.length > 0) {
			deleteOpen = true;
			return;
		}
		if (
			!(await confirm({
				title: m.rbac_delete_title({ name: templateLabel(templateName) }),
				message: m.rbac_delete_plain_message(),
				confirmLabel: m.common_delete(),
				variant: 'danger'
			}))
		)
			return;
		await deleteTemplate(templateName);
	}

	function referencingRolesFor(name: string): { name: string; members: number }[] {
		return roles
			.filter((r) => (r.data.template_refs ?? []).includes(name))
			.map((r) => ({
				name: `iam.Roles.${r.data.name ?? ''}`,
				members: memberCountByRoleId.get(r.meta.id) ?? 0
			}));
	}

	function templateLabel(name: string): string {
		const t = templates.find((item) => (item.data.name ?? '') === name);
		return t?.data.label?.trim() || name;
	}

	async function resolveDelete(mode: 'detach' | 'remove') {
		const name = selectedName;
		if (!name) return;
		deleting = true;
		actionError = undefined;
		try {
			const refs = referencingRolesFor(name);
			for (const entry of refs) {
				const roleName = roleDocIdToName(entry.name);
				const role = roles.find((r) => (r.data.name ?? '') === roleName);
				if (!role) continue;
				const payload =
					mode === 'detach'
						? { template_refs: [] }
						: templateRemovalWrite(role.data.template_refs ?? [], name);
				await driver.domain('iam').doctype('Roles').doc(entry.name).update(payload);
			}
			await deleteTemplate(name);
			deleteOpen = false;
		} catch (err) {
			const banner = toBannerError(err);
			actionError = banner.message;
			actionDetails = banner.details;
		} finally {
			deleting = false;
		}
	}

	async function deleteTemplate(templateName: string): Promise<void> {
		const docId = templateIdByName.get(templateName);
		if (!docId) throw new Error(m.configure_templates_missing({ name: templateName }));
		await driver.domain('iam').doctype('RoleTemplate').doc(docId).delete();
		if (selectedName === templateName) selectedName = '';
		await loadAll();
		await invalidateAll();
	}

	// ── Create ────────────────────────────────────────────────────────────
	let newOpen = $state(false);

	// Known template names, for the create dialog's inline duplicate hint.
	const templateNames = $derived(
		templates.map((t) => String(t.data.name ?? '')).filter((n) => n.length > 0)
	);

	async function createTemplate(
		name: string,
		label: string,
		description: string
	): Promise<string | { message: string; details: string[] } | null> {
		try {
			await driver.domain('iam').doctype('RoleTemplate').create({
				name,
				label,
				description,
				permissions: [],
				visible_tags: defaultVisibleTags()
			});
			await loadAll();
			selectedName = name;
			return null;
		} catch (err) {
			const banner = toBannerError(err);
			return banner.details.length > 0 ? banner : banner.message;
		}
	}
</script>

<svelte:head>
	<title>{m.configure_templates_page_title()}</title>
</svelte:head>

<div class="page">
	<PageHeader title={m.configure_templates_title()} subtitle={m.configure_templates_subtitle()}>
		{#snippet actions()}
			<Button variant="primary" size="sm" onclick={() => (newOpen = true)}>
				{#snippet iconLeft()}
					<Plus size={14} strokeWidth={2} aria-hidden="true" />
				{/snippet}
				{m.rbac_new_template()}
			</Button>
		{/snippet}
	</PageHeader>

	{#if loadError}
		<AlertBanner message={loadError} dismissable onDismiss={() => (loadError = undefined)} />
	{/if}
	{#if actionError}
		<AlertBanner
			message={actionError}
			details={actionDetails}
			dismissable
			onDismiss={() => {
				actionError = undefined;
				actionDetails = [];
			}}
		/>
	{/if}

	{#if !loaded}
		<p class="status">{m.configure_templates_loading()}</p>
	{:else if registry.size === 0}
		<p class="status">{m.configure_roles_no_registry()}</p>
	{:else}
		<div class="tpl-layout">
			<nav class="tpl-nav" aria-label={m.configure_templates_nav_aria()}>
				{#if templates.length === 0}
					<p class="tpl-nav-empty">{m.configure_templates_empty()}</p>
				{/if}
				{#each templates as t (t.meta.id)}
					{@const name = t.data.name ?? ''}
					<button
						type="button"
						class="tpl-nav-item"
						class:tpl-nav-active={name === selectedName}
						onclick={() => (selectedName = name)}
					>
						<span
							class="tpl-nav-dot"
							style="background: {templateDotColor(name)}"
							aria-hidden="true"
						></span>
						<span class="tpl-nav-text">
							<span class="tpl-nav-label">{t.data.label?.trim() || name}</span>
							<span class="tpl-nav-meta">
								{m.rbac_picker_rights({ count: rightsCount(t) })}
								· {m.rbac_nav_used_by({ roles: usedByCount(name), members: membersOf(name) })}
								{#if sourceOf(t)}
									· {sourceOf(t)}
								{/if}
							</span>
						</span>
					</button>
				{/each}
			</nav>

			<div class="tpl-main">
				<TemplateEditor
					{registry}
					{domains}
					template={selectedTemplate}
					onsave={saveTemplate}
					ondelete={handleDeleteRequest}
					busy={saving || deleting}
				/>
			</div>
		</div>
	{/if}
</div>

<NewTemplateDialog bind:open={newOpen} existingNames={templateNames} oncreate={createTemplate} />

<TemplateImpactDialog
	bind:open={impactOpen}
	templateLabel={selectedName ? templateLabel(selectedName) : ''}
	{impact}
	{saving}
	onconfirm={confirmImpact}
/>

<TemplateDeleteDialog
	bind:open={deleteOpen}
	templateLabel={selectedName ? templateLabel(selectedName) : ''}
	{referencingRoles}
	busy={deleting}
	onconfirm={resolveDelete}
/>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1200px;
		margin: 0 auto;
	}

	.status {
		font-size: 13px;
		color: var(--text-3);
	}

	.tpl-layout {
		display: grid;
		grid-template-columns: 300px minmax(0, 1fr);
		gap: 20px;
		align-items: start;
	}
	.tpl-nav {
		display: flex;
		flex-direction: column;
		gap: 6px;
		position: sticky;
		top: 16px;
	}
	.tpl-nav-empty {
		font-size: 13px;
		color: var(--text-3);
		padding: 8px 4px;
	}
	.tpl-nav-item {
		display: flex;
		align-items: flex-start;
		gap: 9px;
		text-align: left;
		border: 1px solid var(--border);
		background: var(--surface);
		border-radius: var(--r-lg);
		padding: 10px 12px;
		cursor: pointer;
	}
	.tpl-nav-item:hover {
		background: var(--surface-2);
	}
	.tpl-nav-active {
		border-color: var(--accent);
		background: color-mix(in srgb, var(--accent-weak) 40%, var(--surface));
	}
	.tpl-nav-dot {
		width: 8px;
		height: 8px;
		border-radius: 50%;
		flex: none;
		margin-top: 6px;
	}
	.tpl-nav-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
		min-width: 0;
	}
	.tpl-nav-label {
		font-size: 13.5px;
		font-weight: 600;
		color: var(--text);
	}
	.tpl-nav-meta {
		font-size: 11.5px;
		color: var(--text-3);
	}

	@media (max-width: 900px) {
		.tpl-layout {
			grid-template-columns: 1fr;
		}
		.tpl-nav {
			position: static;
		}
	}
</style>
