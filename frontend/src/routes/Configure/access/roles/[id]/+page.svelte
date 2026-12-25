<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { page } from '$app/state';
	import { goto, invalidateAll } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { untrack } from 'svelte';
	import type { Component } from 'svelte';
	import { SvelteMap } from 'svelte/reactivity';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import RowList from '$lib/components/primitives/data/RowList.svelte';
	import RowItem from '$lib/components/primitives/data/RowItem.svelte';
	import Toggle from '$lib/components/primitives/forms/Toggle.svelte';
	import Input from '$lib/components/primitives/forms/Input.svelte';
	import Select from '$lib/components/primitives/forms/Select.svelte';
	import type { SelectOption } from '$lib/components/primitives/forms/Select.svelte';
	import ChapterNav from '$lib/components/primitives/surfaces/ChapterNav.svelte';
	import type { Chapter } from '$lib/components/primitives/surfaces/ChapterNav.svelte';
	import { createChapterScroll } from '$lib/components/primitives/surfaces/chapterScroll.svelte.js';
	import RoleMemberRow from '$lib/components/features/admin/RoleMemberRow.svelte';
	import RbacEditor from '$lib/components/features/admin/RbacEditor.svelte';
	import {
		roleOptions,
		type PermissionRaw,
		type TemplateListItem
	} from '$lib/components/features/admin/rbacModel.js';
	import {
		ArrowLeft,
		Cable,
		Check,
		Code,
		FileText,
		Info,
		Lock,
		Plug,
		ShieldCheck,
		Sparkles,
		UserPlus,
		Users,
		Zap
	} from '@lucide/svelte';
	import { DocumentDataDriver } from '$lib/datasource/DocumentDriver.js';
	import { DoctypeRegistry } from '$lib/datasource/DoctypeRegistry.js';
	import { createMutator } from '$lib/utils/mutator.svelte.js';
	import { applyRoleChange } from '$lib/authorization/accountRoles.js';
	import { roleDocIdToName, humanizeRoleName, hasRole } from '$lib/authorization/roleMembership.js';
	import { onPermissionRefresh } from '$lib/authorization/permissionRefresh.svelte.js';
	import { toBannerError, errorMessage } from '$lib/datasource/bannerError.js';
	import {
		budgetInputToValue,
		budgetInputValid,
		budgetPerDayHint,
		budgetToInput
	} from '$lib/iam/roleBudget.js';
	import { levelToInput, parseLevelInput, ROLE_LEVEL_MAX } from '$lib/iam/roleLevel.js';
	import {
		CONNECTIVITY_CHANNELS,
		type RoleContent,
		type AccountContent
	} from '$lib/iam/content.js';
	import { setUnsavedEditsGate, clearUnsavedEditsGate } from '$lib/unsavedEdits.js';
	import { confirm } from '$lib/confirm.svelte';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Role page — everything about one role on a single surface, chaptered
	 * like the settings pages (sticky chapter rail, scroll-spy sections).
	 *
	 * Three chapters: Details (the mutable role fields: `level`,
	 * `description`, the connectivity channels and the assistant token
	 * budget), Grants (the per-doctype matrix through `RbacEditor`), and
	 * Members (the accounts holding the role). The role switcher lives in
	 * the page header — switching routes the URL, and every chapter
	 * re-loads for that role.
	 *
	 * The role id in the URL is the role document id (`iam.Roles.{name}`).
	 *
	 * Save intent is split exactly like the backend's write rules
	 * (`RBAC::RoleComposition.normalize`): the Details save PATCHes only
	 * `level` / `description` / `connectivity` / `assistant_token_budget` —
	 * never `permissions` or `visible_tags` — so it can never detach a
	 * composed role. Rights writes belong to the editor alone.
	 *
	 * The unsaved-edits gate guards both dirty surfaces (the details form
	 * registers its own gate; the editor registers its own) and the header
	 * switcher asks the form first through the editor's `onBeforeRoleSwitch`.
	 */

	type RoleListItem = { data: RoleContent; meta: { id: string; mid: string } };
	type AccountListItem = { data: AccountContent; meta: { id: string } };

	const roleId = $derived(page.params.id ?? '');
	const urlRoleName = $derived(roleDocIdToName(roleId));
	const roleName = $derived(humanizeRoleName(urlRoleName));

	// The backend pins credential-less requests to the seeded `anonymous`
	// role (`iam.Roles.anonymous`) — its read grants are the public API
	// surface (data/seeds/iam.Roles/documents.yml). The page mirrors that
	// contract with a callout instead of leaving it in the seed text.
	const ANONYMOUS_ROLE = 'anonymous';
	const isAnonymousRole = $derived(urlRoleName === ANONYMOUS_ROLE);

	// ── Details form state ────────────────────────────────────────────
	let description = $state('');
	// Held as text so an emptied input reads as a validation error instead
	// of a silent zero; `parseLevelInput` owns the number.
	let level = $state('');
	let connectivity: string[] = $state([]);
	// The explicit Unlimited switch owns the null: checked clears the input and
	// the save sends an explicit null (the update pipeline restores it).
	let unlimited = $state(true);
	// Text state so an emptied input reads as "no budget" (unlimited).
	let assistantBudget = $state('');
	let committedDescription = $state('');
	let committedLevel = $state('');
	let committedConnectivity: string[] = $state([]);
	let committedUnlimited = $state(true);
	let committedBudget = $state('');
	let saving = $state(false);
	let actionError = $state<string | undefined>(undefined);
	let actionDetails = $state<string[]>([]);

	// ── Connectivity display metadata ──────────────────────────────────
	// One card per channel of the closed `connectivity` vocabulary — the
	// ids are checked against it at compile time, and the array order is
	// the display order.
	type Channel = (typeof CONNECTIVITY_CHANNELS)[number];
	const CHANNELS: { id: Channel; label: string; description: string; icon: Component }[] = [
		{
			id: 'api',
			label: m.configure_role_channel_api_label(),
			description: m.configure_role_channel_api_desc(),
			icon: Code
		},
		{
			id: 'mcp',
			label: m.configure_role_channel_mcp_label(),
			description: m.configure_role_channel_mcp_desc(),
			icon: Plug
		},
		{
			id: 'webhook',
			label: m.configure_role_channel_webhook_label(),
			description: m.configure_role_channel_webhook_desc(),
			icon: Zap
		},
		{
			id: 'assistant',
			label: m.configure_role_channel_assistant_label(),
			description: m.configure_role_channel_assistant_desc(),
			icon: Sparkles
		}
	];

	// ── Grants editor host state ──────────────────────────────────────
	let registry = $state<Map<string, Record<string, unknown>>>(new Map());
	let roles = $state<RoleListItem[]>([]);
	let domains = $state<{ id: string; data: Record<string, unknown> }[]>([]);
	let templates = $state<TemplateListItem[]>([]);
	let templateMidByName = $state<Map<string, string>>(new Map());
	let accountNames = new SvelteMap<string, string>();
	let memberCountByRoleName = new SvelteMap<string, number>();
	let templatesDegraded = $state(false);

	// The editor's picker selection. A writable derived over the URL: the
	// header switcher's `bind:` assigns an override until the URL-sync effect
	// below navigates, which re-derives from the new path (the same pattern
	// the former grants tab used).
	let selectedRoleId = $derived(urlRoleName);

	// ── Chapter rail + header switcher ────────────────────────────
	let editorRef: { switchRole: (next: string) => Promise<boolean> } | undefined = $state();

	// The header switcher's shown value. Bound, so a selection writes it
	// immediately; a denied confirm reverts it to the committed role.
	let switchValue = $state('');
	$effect(() => {
		// Follow the URL and the editor's accepted switches.
		if (switchValue !== selectedRoleId) switchValue = selectedRoleId;
	});

	/** Header switcher → the editor's switch flow (its own dirty confirm
	 * plus the details-form confirm through `onBeforeRoleSwitch`). A denied
	 * confirm reverts the shown value; the Select's display follows the
	 * bound state. */
	async function onHeaderSwitch(next: string) {
		if (next === selectedRoleId) return;
		const switched = (await editorRef?.switchRole(next)) ?? false;
		if (!switched) switchValue = selectedRoleId;
	}

	const chapters: Chapter[] = [
		{ id: 'details', label: m.configure_role_details_tab(), icon: FileText },
		{ id: 'grants', label: m.configure_domains_tab_grants(), icon: ShieldCheck },
		{ id: 'members', label: m.configure_role_members_tab(), icon: Users }
	];

	const chapterScroll = createChapterScroll({
		ids: () => chapters.map((c) => c.id),
		prefix: 'role-chapter'
	});

	let rootEl: HTMLElement | undefined = $state();

	$effect(() => {
		const el = rootEl;
		if (!el) return;
		return chapterScroll.watch(el);
	});

	// ── Members state ─────────────────────────────────────────────────
	let accounts = $state<AccountListItem[]>([]);
	let loadError = $state<string | undefined>(undefined);
	let loaded = $state(false);

	// One busy/error channel for the add / remove actions.
	const mutator = createMutator();

	// Add-account picker value (Bits UI Combobox binds a single string).
	let addValue = $state('');

	// Single shared driver for all reads and writes on this page.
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
			templates = templatesRes.data;
			templateMidByName = new Map(
				templatesRes.data.map((item) => [String(item.data.name ?? ''), item.meta.mid])
			);
			templatesDegraded = false;
		} else {
			// Degraded: an empty template set is safe — the editor only
			// iterates the array. The banner names the missing grant so the
			// state is never mistaken for real data.
			templates = [];
			templateMidByName = new Map();
			templatesDegraded = true;
		}
	}

	// Reload only the templates, for the picker's open path. A sequence guard
	// drops a stale response when a newer load starts (a page reload or a
	// second open).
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
			const [reg, rolesRes, domainsRes, accountsRes, templatesRes] = await Promise.all([
				DoctypeRegistry.cached(driver),
				driver.domain('iam').doctype('Roles').list({ items: 500 }),
				driver.domain('core').doctype('Domain').list({ items: 500 }),
				driver.domain('iam').doctype('Account').list({ items: 10000 }),
				templatesAttempt
			]);

			// Exclude draft domains — their doctype shapes are not authoritative
			// until published. Keep both the domain cards and their doctypes out.
			const publishedDomains = domainsRes.data.filter(
				(item: { data: Record<string, unknown> }) => item.data.draft !== true
			);
			const publishedDomainIds = new Set(publishedDomains.map((item) => item.meta.id));
			const filteredRegistry = untrack(() => new SvelteMap<string, Record<string, unknown>>());
			for (const [qualified, def] of reg.doctypeDefinitions) {
				const dot = qualified.indexOf('.');
				const domain = dot === -1 ? '' : qualified.slice(0, dot);
				if (publishedDomainIds.has(domain)) untrack(() => filteredRegistry.set(qualified, def));
			}
			registry = filteredRegistry;
			domains = publishedDomains.map((item) => ({ id: item.meta.id, data: item.data }));

			// The picker doubles as a role switcher, so it carries every role —
			// not only the one in the URL.
			const roleItems = rolesRes.data as unknown as RoleListItem[];
			roles = roleItems;

			if (templatesSeqAtLoad === templatesSeq) applyTemplates(templatesRes);

			const accountItems = accountsRes.data as AccountListItem[];
			accounts = accountItems;

			// Member count per role name (the editor and picker operate on
			// names) and the account id → name map for the "detached by"
			// provenance. There is no array-contains filter on the list API,
			// so this is a client-side pass (mirrors the backend Lua guard in
			// data/seeds/iam.Roles/script.lua). Both maps are SvelteMaps —
			// replaced in place so the editor's props update reactively.
			const idToName = new Map<string, string>();
			for (const r of roleItems) idToName.set(r.meta.id, String(r.data.name ?? ''));
			memberCountByRoleName.clear();
			accountNames.clear();
			for (const acc of accountItems) {
				accountNames.set(acc.meta.id, String(acc.data.name ?? acc.data.email ?? acc.meta.id));
				const arr = acc.data?.roles;
				if (!Array.isArray(arr)) continue;
				for (const rid of arr) {
					if (typeof rid !== 'string') continue;
					const name = idToName.get(rid);
					if (name) memberCountByRoleName.set(name, (memberCountByRoleName.get(name) ?? 0) + 1);
				}
			}

			// Seed the details form from the loaded role (the list carries the
			// same content a `.show()` would).
			const current = roleItems.find((r) => r.meta.id === roleId);
			if (current) seedForm(current.data);
			else resetForm();

			loadError = undefined;
		} catch (err) {
			loadError = errorMessage(err);
		} finally {
			loaded = true;
		}
	}

	function seedForm(data: RoleContent) {
		const desc = String(data.description ?? '');
		description = desc;
		committedDescription = desc;
		level = levelToInput(data.level);
		committedLevel = level;
		connectivity = Array.isArray(data.connectivity) ? data.connectivity : [];
		committedConnectivity = [...connectivity];
		assistantBudget = budgetToInput(data.assistant_token_budget);
		committedBudget = assistantBudget;
		unlimited = data.assistant_token_budget == null;
		committedUnlimited = unlimited;
	}

	// The role id in the URL is stale (deleted elsewhere, bad deep link) —
	// park the form on empty values; the editor renders its empty state.
	function resetForm() {
		description = '';
		committedDescription = '';
		level = '';
		committedLevel = '';
		connectivity = [];
		committedConnectivity = [];
		assistantBudget = '';
		committedBudget = '';
		unlimited = true;
		committedUnlimited = true;
	}

	$effect(() => {
		// Re-fetch when the role id in the URL changes (picker switch,
		// back/forward) or the page re-enters.
		void page.url.pathname;
		void roleId;
		loadAll();
	});

	// Reflect the editor picker's selection into the URL path. `goto` swaps
	// the role segment; the `$effect` watching `roleId` then re-seeds the
	// form and refetches. `replaceState: false` so back/forward tracks
	// picker switches.
	$effect(() => {
		if (!selectedRoleId || selectedRoleId === urlRoleName) return;
		goto(resolve('/Configure/access/roles/[id]', { id: `iam.Roles.${selectedRoleId}` }), {
			replaceState: false,
			noScroll: true
		});
	});

	// Reload on permission refresh (matches the configure layout).
	onPermissionRefresh(() => {
		void loadAll();
		void invalidateAll();
	});

	// ── Details form validation + dirty ───────────────────────────────
	// The cap parses as the exact integer or the compact k/m/b shorthand
	// (see `parseBudgetInput`); the Unlimited switch skips validation. The
	// backend re-validates against the `integer` field type.
	const budgetValid = $derived(budgetInputValid(unlimited, assistantBudget));
	// Level is required, integer, 0–100.
	const levelValid = $derived(parseLevelInput(level) !== null);
	const connectivityDirty = $derived(
		connectivity.length !== committedConnectivity.length ||
			connectivity.some((c) => !committedConnectivity.includes(c))
	);
	const formDirty = $derived(
		description !== committedDescription ||
			level !== committedLevel ||
			connectivityDirty ||
			unlimited !== committedUnlimited ||
			(!unlimited && assistantBudget.trim() !== committedBudget.trim())
	);

	// The budget card exists only while the assistant channel is selected;
	// the save skips its validation (and the field) while it is hidden.
	const hasAssistantChannel = $derived(connectivity.includes('assistant'));
	const canSave = $derived(
		formDirty && !saving && levelValid && (!hasAssistantChannel || budgetValid)
	);

	// Average daily spend the cap implies, for the hint under the input —
	// a glance value, so it abbreviates to k/m/b while the input keeps the
	// exact integer. The parse owns the shorthand (`50b`); a null hides
	// the hint.
	const perDayHint = $derived(unlimited || !budgetValid ? null : budgetPerDayHint(assistantBudget));

	function toggleChannel(channel: string) {
		connectivity = connectivity.includes(channel)
			? connectivity.filter((c) => c !== channel)
			: [...connectivity, channel];
	}

	async function saveDetails() {
		const nextLevel = parseLevelInput(level);
		if (!canSave || nextLevel === null) return;
		saving = true;
		actionError = undefined;
		actionDetails = [];
		try {
			// Powers only — the payload never carries rights keys, so a
			// composed role stays composed (see RBAC::RoleComposition). The
			// budget rides along only while the assistant channel is
			// selected: a deselected channel leaves the stored budget
			// untouched. An explicit null unsets the field (unlimited) — the
			// update pipeline restores explicit nulls from the patch.
			const patch: {
				level: number;
				description: string;
				connectivity: string[];
				assistant_token_budget?: number | null;
			} = { level: nextLevel, description, connectivity };
			if (hasAssistantChannel)
				patch.assistant_token_budget = budgetInputToValue(unlimited, assistantBudget);
			await driver.domain('iam').doctype('Roles').doc(roleId).update(patch);
			await loadAll();
			await invalidateAll();
		} catch (err) {
			const banner = toBannerError(err);
			actionError = banner.message;
			actionDetails = banner.details;
		} finally {
			saving = false;
		}
	}

	function discardDetails() {
		description = committedDescription;
		level = committedLevel;
		connectivity = [...committedConnectivity];
		unlimited = committedUnlimited;
		assistantBudget = committedBudget;
		actionError = undefined;
		actionDetails = [];
	}

	// ── Unsaved-edits gate (the details form; the editor registers its own) ──
	const formGate = () => formDirty;
	$effect(() => {
		setUnsavedEditsGate(formGate);
		return () => clearUnsavedEditsGate(formGate);
	});

	// ── Editor callbacks ──────────────────────────────────────────────
	const roleIdByName = $derived(new Map(roles.map((r) => [String(r.data.name ?? ''), r.meta.id])));

	// The committed level of the role in the URL — the header badge shows
	// the stored value, not the draft in the level input.
	const roleLevel = $derived.by(() => {
		const current = roles.find((r) => r.meta.id === roleId);
		return current && typeof current.data.level === 'number' ? current.data.level : null;
	});

	// Asked before the editor's picker leaves the current role. When the
	// details form holds unsaved edits, confirm first — the editor's own
	// rights-dirty confirm runs after.
	async function confirmFormDiscard(nextRoleName: string): Promise<boolean> {
		if (!formDirty) return true;
		return await confirm({
			title: m.admin_confirm_discard_title(),
			message: m.admin_confirm_discard_switch({
				current: roleName,
				next: humanizeRoleName(nextRoleName)
			}),
			confirmLabel: m.admin_discard_button(),
			variant: 'danger'
		});
	}

	// Persist the editor's write back to the `iam.Roles` document. The payload
	// is partial by mode: `template_refs` (composed save — the server re-merges
	// the templates and fans out) or `permissions` + `visible_tags` (custom
	// save — a composed role detaches server-side).
	async function saveRole(
		roleName: string,
		payload: {
			template_refs?: string[];
			permissions?: PermissionRaw[];
			visible_tags?: unknown;
		}
	): Promise<void> {
		const docId = roleIdByName.get(roleName);
		if (!docId)
			throw new Error(m.configure_roles_save_missing({ name: humanizeRoleName(roleName) }));
		await driver.domain('iam').doctype('Roles').doc(docId).update(payload);
		await loadAll();
		await invalidateAll();
	}

	// Delete the role this page shows, then return to the roles list. The
	// editor confirms and guards the button (the backend Lua guard refuses
	// while any account still holds the role).
	async function deleteRole(roleName: string): Promise<void> {
		const docId = roleIdByName.get(roleName);
		if (!docId)
			throw new Error(m.configure_roles_delete_missing({ name: humanizeRoleName(roleName) }));
		await driver.domain('iam').doctype('Roles').doc(docId).delete();
		await goto(resolve('/Configure/access/roles'));
	}

	// Save the current custom role's rights as a new template. Creates the
	// `iam.RoleTemplate` document from the working copy; `follow` additionally
	// writes `template_refs` on the role, which turns it composed.
	async function saveAsTemplate(
		payload: { name: string; label: string; description: string; follow: boolean },
		rights: { permissions: PermissionRaw[]; visible_tags: unknown }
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

	// ── Members ───────────────────────────────────────────────────────
	// Members of this role: accounts whose `roles` array contains the role id.
	const members = $derived(
		accounts
			.filter((acc) => hasRole(acc.data.roles, roleId))
			.sort((a, b) => {
				const na = a.data.name ?? a.data.email ?? a.meta.id;
				const nb = b.data.name ?? b.data.email ?? b.meta.id;
				return na.localeCompare(nb);
			})
	);

	// Candidates for the add-account picker: accounts NOT yet assigned.
	const addCandidates = $derived(
		accounts
			.filter((acc) => !hasRole(acc.data.roles, roleId))
			.map((acc) => ({
				value: acc.meta.id,
				label: acc.data.name ?? acc.data.email ?? acc.meta.id,
				email: acc.data.email
			}))
			.sort((a, b) => a.label.localeCompare(b.label))
	);

	const addOptions = $derived<SelectOption[]>(
		addCandidates.map((c) => ({ value: c.value, label: c.label }))
	);

	const selectedCandidate = $derived(addCandidates.find((c) => c.value === addValue) ?? null);

	async function addSelected() {
		if (!selectedCandidate) return;
		const account = accounts.find((a) => a.meta.id === selectedCandidate.value);
		if (!account) return;
		await mutator.run(`add::${account.meta.id}`, async () => {
			await applyRoleChange(driver, account.meta.id, account.data, 'assign', roleId);
			addValue = '';
			await loadAll();
			await invalidateAll();
		});
	}

	async function removeMember(accountId: string) {
		const account = accounts.find((a) => a.meta.id === accountId);
		if (!account) return;
		await mutator.run(`rm::${accountId}`, async () => {
			await applyRoleChange(driver, accountId, account.data, 'unassign', roleId);
			await loadAll();
			await invalidateAll();
		});
	}

	function isDefault(account: AccountListItem): boolean {
		const d = account.data.default_role;
		return typeof d === 'string' && d.length > 0 && d === roleId;
	}
</script>

<svelte:head>
	<title>{m.configure_role_page_title({ name: roleId })}</title>
</svelte:head>

<div class="page">
	<PageHeader title={m.configure_role_heading({ name: roleName })} subtitle={roleId}>
		{#snippet actions()}
			{#if roleLevel !== null}
				<span class="level-badge">
					{m.configure_roles_level_column()}
					<span class="level-num mono">{roleLevel}</span>
				</span>
			{/if}
			<div class="header-switcher">
				<Select
					bind:value={switchValue}
					onValueChange={onHeaderSwitch}
					options={roleOptions(roles)}
					placeholder={m.admin_role_placeholder()}
					ariaLabel={m.common_role()}
					disabled={!loaded}
				/>
			</div>
			<Button variant="ghost" size="sm" href="/Configure/access/roles">
				{#snippet iconLeft()}
					<ArrowLeft size={13} strokeWidth={2} aria-hidden="true" />
				{/snippet}
				{m.configure_role_back_button()}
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
	{#if mutator.error}
		<AlertBanner message={mutator.error} dismissable onDismiss={() => mutator.clearError()} />
	{/if}

	{#if isAnonymousRole}
		<aside class="anon-callout">
			<Info size={15} stroke-width={1.9} aria-hidden="true" />
			<p>{m.configure_role_anonymous_note()}</p>
		</aside>
	{/if}

	{#if !loaded}
		<p class="status">{m.configure_role_loading()}</p>
	{:else}
		<div class="role-shell" bind:this={rootEl}>
			<div class="chapter-content">
				<!-- ── Details: identity, connectivity, budget ─────────── -->
				<section id="role-chapter-details" class="detail-chapter" aria-labelledby="details-heading">
					<div class="group">
						<div class="group-head">
							<h2 id="details-heading" class="group-heading">
								<FileText size={14} stroke-width={1.9} aria-hidden="true" />
								{m.configure_role_details_tab()}
							</h2>
							<p class="group-note">{m.configure_role_details_subtitle()}</p>
						</div>

						<div class="general-grid">
							<div class="field">
								<span class="field-label" id="role-name-label">{m.common_name()}</span>
								<div class="locked-name" aria-labelledby="role-name-label">
									<Lock size={13} stroke-width={1.9} aria-hidden="true" />
									<span class="field-value mono">{roleName}</span>
								</div>
							</div>

							<div class="level-field">
								<Input
									type="text"
									label={m.admin_new_role_level_label()}
									placeholder={m.admin_new_role_level_placeholder()}
									bind:value={level}
									inputmode="numeric"
									suffix={`/${ROLE_LEVEL_MAX}`}
									error={levelValid
										? undefined
										: level.trim() === ''
											? m.admin_new_role_level_required()
											: m.admin_new_role_level_error()}
									helper={m.admin_new_role_level_helper()}
								/>
							</div>

							<label class="field desc-field" for="role-description">
								<span class="field-label-row">
									<span class="field-label">
										{m.common_description()}
										<span class="field-optional">{m.configure_role_desc_editable()}</span>
									</span>
									<span class="char-count">
										{m.configure_role_desc_count({ count: description.length })}
									</span>
								</span>
								<textarea
									id="role-description"
									class="desc-input"
									bind:value={description}
									rows="4"
									placeholder={m.admin_new_role_desc_placeholder()}></textarea>
							</label>
						</div>
					</div>

					<div class="group">
						<div class="group-head">
							<h2 class="group-heading">
								<Cable size={14} stroke-width={1.9} aria-hidden="true" />
								{m.configure_role_assistant_label()}
							</h2>
							<p class="group-note">{m.configure_role_channels_helper()}</p>
						</div>

						<div class="channel-grid" role="group" aria-label={m.configure_role_assistant_label()}>
							{#each CHANNELS as ch (ch.id)}
								<button
									type="button"
									class="channel-card"
									class:on={connectivity.includes(ch.id)}
									aria-pressed={connectivity.includes(ch.id)}
									onclick={() => toggleChannel(ch.id)}
								>
									<span class="channel-icon" aria-hidden="true">
										<ch.icon size={16} stroke-width={1.9} />
									</span>
									<span class="channel-text">
										<span class="channel-name">{ch.label}</span>
										<span class="channel-desc">{ch.description}</span>
									</span>
									<span class="channel-mark" aria-hidden="true">
										{#if connectivity.includes(ch.id)}
											<Check size={12} stroke-width={3} />
										{/if}
									</span>
								</button>
							{/each}
						</div>
					</div>

					{#if hasAssistantChannel}
						<div class="group">
							<div class="group-head group-head-split">
								<div class="group-head-copy">
									<h2 class="group-heading">
										<Sparkles size={14} stroke-width={1.9} aria-hidden="true" />
										{m.configure_role_budget_title()}
									</h2>
									<p class="group-note">{m.configure_role_budget_helper()}</p>
								</div>
								<Toggle
									label={m.configure_role_budget_unlimited()}
									bind:checked={unlimited}
									onchange={() => {
										// Checking Unlimited clears the input; unchecking just
										// re-enables it (the text stays as committed).
										if (unlimited) assistantBudget = '';
									}}
								/>
							</div>
							<div class="budget-body">
								<Input
									type="text"
									label={m.configure_role_budget_label()}
									placeholder={m.configure_role_budget_placeholder()}
									bind:value={assistantBudget}
									suffix={m.configure_role_budget_unit()}
									disabled={unlimited}
									error={!unlimited && assistantBudget.trim() !== '' && !budgetValid
										? m.configure_role_budget_error()
										: undefined}
								/>
								{#if perDayHint}
									<p class="per-day">
										{m.configure_role_budget_per_day({ count: perDayHint })}
									</p>
								{/if}
							</div>
						</div>
					{/if}

					{#if formDirty}
						<div class="save-bar">
							<p class="save-note" role="status">
								<span class="save-dot" aria-hidden="true"></span>
								{m.configure_role_unsaved()}
							</p>
							<div class="save-actions">
								<Button variant="ghost" size="md" disabled={saving} onclick={discardDetails}>
									{m.admin_discard_button()}
								</Button>
								<Button variant="primary" size="md" disabled={!canSave} onclick={saveDetails}>
									{saving ? m.common_saving() : m.configure_role_save_button()}
								</Button>
							</div>
						</div>
					{/if}
				</section>

				<!-- ── Grants: the per-doctype matrix ─────────────────── -->
				<section id="role-chapter-grants" class="group" aria-labelledby="grants-heading">
					<div class="group-head">
						<h2 id="grants-heading" class="group-heading">
							<ShieldCheck size={14} stroke-width={1.9} aria-hidden="true" />
							{m.configure_domains_tab_grants()}
						</h2>
						<p class="group-note">{m.configure_role_grants_subtitle()}</p>
					</div>

					{#if templatesDegraded}
						<AlertBanner variant="warn" message={m.configure_roles_templates_unavailable()} />
					{/if}
					{#if registry.size > 0}
						<RbacEditor
							{registry}
							{roles}
							{domains}
							{templates}
							{templateMidByName}
							{accountNames}
							templatesUnavailable={templatesDegraded}
							onTemplatePickerOpen={refreshTemplates}
							hidePicker
							bind:this={editorRef}
							bind:selectedRoleId
							onsave={saveRole}
							onBeforeRoleSwitch={confirmFormDiscard}
							ondelete={deleteRole}
							onsavetemplate={saveAsTemplate}
							{memberCountByRoleName}
						/>
					{:else}
						<p class="status">{m.configure_roles_no_registry()}</p>
					{/if}
				</section>

				<!-- ── Members: accounts holding this role ────────────── -->
				<section id="role-chapter-members" class="group" aria-labelledby="members-heading">
					<div class="group-head">
						<h2 id="members-heading" class="group-heading">
							<Users size={14} stroke-width={1.9} aria-hidden="true" />
							{m.configure_role_members_tab()}
						</h2>
						<p class="group-note">{m.configure_role_members_subtitle()}</p>
					</div>

					<div class="add-section">
						<div class="add-row">
							<div class="add-picker">
								<Select
									bind:value={addValue}
									options={addOptions}
									placeholder={m.configure_assignments_add_account_placeholder()}
									searchable
								>
									{#snippet renderItem({ value, label })}
										{@const candidate = addCandidates.find((c) => c.value === value)}
										<div class="option">
											<span class="option-label">{label}</span>
											{#if candidate?.email}
												<span class="option-email">{candidate.email}</span>
											{/if}
										</div>
									{/snippet}
								</Select>
							</div>
							<Button
								variant="primary"
								size="md"
								disabled={!selectedCandidate || mutator.busy}
								onclick={addSelected}
							>
								{#snippet iconLeft()}
									<UserPlus size={14} strokeWidth={2} aria-hidden="true" />
								{/snippet}
								{m.configure_assignments_add_to_role()}
							</Button>
						</div>
						{#if addCandidates.length === 0}
							<p class="muted-line">{m.configure_role_members_all_assigned()}</p>
						{/if}
					</div>

					{#if members.length === 0}
						<RowList>
							<RowItem empty>
								<span class="empty-line">{m.configure_assignments_members_empty()}</span>
							</RowItem>
						</RowList>
					{:else}
						<RowList>
							{#each members as acc (acc.meta.id)}
								<RoleMemberRow
									title={acc.data.name ?? acc.meta.id}
									email={acc.data.email}
									metaId={acc.meta.id}
									status={acc.data.status}
									isDefault={isDefault(acc)}
									removing={mutator.busyId === acc.meta.id}
									disabled={mutator.busy}
									removeTitle={m.configure_role_members_remove_aria()}
									onremove={() => removeMember(acc.meta.id)}
								/>
							{/each}
						</RowList>
					{/if}
				</section>
			</div>

			<ChapterNav
				{chapters}
				activeId={chapterScroll.active}
				onNavigate={chapterScroll.scrollTo}
				label={m.configure_role_nav_aria()}
			/>
		</div>
	{/if}
</div>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1240px;
		margin: 0 auto;
	}

	/* ── Shell — content column + sticky chapter rail on the right ── */

	.role-shell {
		display: grid;
		grid-template-columns: minmax(0, 1fr) 190px;
		gap: 28px;
		align-items: start;
	}

	.chapter-content {
		display: flex;
		flex-direction: column;
		gap: 20px;
		min-width: 0;
	}

	.header-switcher {
		width: 260px;
	}

	/* ── Header badge — the committed authority level ───────────────── */

	.level-badge {
		display: inline-flex;
		align-items: center;
		gap: 5px;
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
		border-radius: var(--r-pill, 999px);
		padding: 3px 10px;
		white-space: nowrap;
	}
	.level-num {
		font-size: 12px;
		color: var(--text);
	}

	/* ── Anonymous-role callout — the public-API-surface contract ────── */

	.anon-callout {
		display: flex;
		align-items: flex-start;
		gap: 10px;
		margin-bottom: 20px;
		padding: 12px 14px;
		background: var(--warn-weak);
		border: 1px solid color-mix(in srgb, var(--warn) 35%, transparent);
		border-radius: var(--r-lg);
	}
	.anon-callout :global(svg) {
		flex: none;
		margin-top: 2px;
		color: var(--warn);
	}
	.anon-callout p {
		margin: 0;
		font-size: 13px;
		line-height: 1.55;
		color: var(--text-2);
	}

	/* ── Group sections (Settings-style cards) ───────────────────── */

	.group {
		display: flex;
		flex-direction: column;
		gap: 16px;
		padding: 20px;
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
		display: inline-flex;
		align-items: center;
		gap: 7px;
		margin: 0;
		font-size: 12px;
		font-weight: 700;
		letter-spacing: 0.06em;
		text-transform: uppercase;
		color: var(--text-2);
	}

	.group-heading :global(svg) {
		color: var(--text-3);
	}

	.group-note {
		margin: 0;
		font-size: 12px;
		color: var(--text-3);
	}

	.detail-chapter {
		display: flex;
		flex-direction: column;
		gap: 16px;
		min-width: 0;
		scroll-margin-top: 20px;
	}

	.general-grid {
		display: grid;
		grid-template-columns: minmax(0, 1fr) 200px;
		gap: 18px;
	}
	.field {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}
	.field-label {
		font-size: 12.5px;
		font-weight: 600;
		color: var(--text-2);
	}
	.field-optional {
		font-weight: 400;
		color: var(--text-3);
	}
	.field-label-row {
		display: flex;
		align-items: baseline;
		justify-content: space-between;
		gap: 12px;
	}
	.char-count {
		font-family: var(--font-mono);
		font-size: 11.5px;
		font-variant-numeric: tabular-nums;
		color: var(--text-3);
	}
	.field-value {
		font-size: 13.5px;
		color: var(--text);
	}
	.mono {
		font-family: var(--font-mono);
	}
	/* The name is immutable (the Lua update hook refuses a `name` patch) —
	   the dashed sunken box reads as locked, not as an input. */
	.locked-name {
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 8px 11px;
		border: 1px dashed var(--border-strong);
		border-radius: var(--r);
		background: var(--sunken);
	}
	.locked-name :global(svg) {
		flex: none;
		color: var(--text-3);
	}
	.locked-name .field-value {
		color: var(--text-2);
	}
	.level-field {
		min-width: 0;
	}
	.desc-field {
		grid-column: 1 / -1;
	}
	.desc-input {
		width: 100%;
		resize: vertical;
		min-height: 80px;
		padding: 8px 10px;
		font-size: 13.5px;
		font-family: var(--font-sans);
		color: var(--text);
		background: var(--surface-2);
		border: 1px solid var(--border);
		border-radius: var(--r-sm, 6px);
	}
	.desc-input:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: -1px;
	}

	/* ── Connectivity cards ─────────────────────────────────────────── */

	.channel-grid {
		display: grid;
		grid-template-columns: repeat(2, minmax(0, 1fr));
		gap: 10px;
	}
	.channel-card {
		display: flex;
		align-items: center;
		gap: 12px;
		padding: 12px;
		text-align: left;
		font: inherit;
		color: var(--text);
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r);
		cursor: pointer;
		transition:
			border-color 0.12s,
			background 0.12s;
	}
	.channel-card:hover {
		border-color: var(--border-strong);
		background: var(--surface-2);
	}
	.channel-card:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}
	.channel-card.on {
		border-color: color-mix(in srgb, var(--accent-ink) 45%, transparent);
		background: var(--accent-weak);
	}
	.channel-icon {
		display: grid;
		place-items: center;
		width: 34px;
		height: 34px;
		flex: none;
		border-radius: var(--r-sm);
		background: var(--surface-2);
		color: var(--text-3);
	}
	.channel-card.on .channel-icon {
		background: color-mix(in srgb, var(--accent-ink) 14%, transparent);
		color: var(--accent-ink);
	}
	.channel-text {
		display: flex;
		flex-direction: column;
		gap: 1px;
		min-width: 0;
		flex: 1;
	}
	.channel-name {
		font-size: 13px;
		font-weight: 600;
	}
	.channel-desc {
		font-size: 12px;
		color: var(--text-3);
	}
	.channel-mark {
		display: grid;
		place-items: center;
		width: 18px;
		height: 18px;
		flex: none;
		border-radius: var(--r-sm);
		border: 1px solid var(--border-strong);
		color: transparent;
	}
	.channel-card.on .channel-mark {
		background: var(--accent);
		border-color: var(--accent);
		color: var(--on-accent);
	}

	/* ── Assistant token budget card ────────────────────────────────── */

	.group-head-split {
		flex-direction: row;
		align-items: flex-start;
		justify-content: space-between;
		gap: 16px;
	}
	.group-head-copy {
		display: flex;
		flex-direction: column;
		gap: 4px;
		min-width: 0;
	}
	.budget-body {
		display: flex;
		flex-direction: column;
		gap: 8px;
		max-width: 420px;
	}
	.per-day {
		margin: 0;
		font-size: 12px;
		font-variant-numeric: tabular-nums;
		color: var(--text-3);
	}

	/* ── Sticky save bar — rendered while the details form is dirty ─── */

	.save-bar {
		position: sticky;
		bottom: 16px;
		z-index: 4;
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 16px;
		padding: 10px 14px;
		background: var(--surface);
		border: 1px solid var(--border-strong);
		border-radius: var(--r-lg);
		box-shadow: var(--sh-1);
	}
	.save-note {
		display: inline-flex;
		align-items: center;
		gap: 8px;
		margin: 0;
		font-size: 12.5px;
		font-weight: 600;
		color: var(--text-2);
	}
	.save-dot {
		width: 8px;
		height: 8px;
		flex: none;
		border-radius: 50%;
		background: var(--warn);
		animation: save-pulse 1.6s ease-in-out infinite;
	}
	@keyframes save-pulse {
		0%,
		100% {
			opacity: 1;
		}
		50% {
			opacity: 0.35;
		}
	}
	.save-actions {
		display: flex;
		gap: 10px;
	}
	.status {
		font-size: 13px;
		color: var(--text-3);
	}

	/* Members */
	.add-section {
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		padding: 14px;
	}
	.add-row {
		display: flex;
		align-items: center;
		gap: 10px;
	}
	.add-picker {
		flex: 1 1 auto;
		min-width: 0;
	}
	.muted-line {
		margin: 10px 2px 0;
		font-size: 12px;
		color: var(--text-3);
	}
	.option {
		display: flex;
		flex-direction: column;
		gap: 1px;
		min-width: 0;
	}
	.option-label {
		font-size: 13px;
		color: var(--text);
	}
	.option-email {
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
	}
	.empty-line {
		color: var(--text-3);
	}

	/* ── Narrow viewports — the rail becomes a top strip ─────────── */

	@media (max-width: 900px) {
		.role-shell {
			grid-template-columns: 1fr;
			gap: 16px;
		}

		/* The rail is the second grid child (right column on desktop);
		   lift it above the content when the grid collapses. */
		.role-shell > :global(.chapter-nav) {
			order: -1;
		}
	}

	@media (max-width: 640px) {
		.general-grid {
			grid-template-columns: 1fr;
		}
		.channel-grid {
			grid-template-columns: 1fr;
		}
		.group-head-split {
			flex-direction: column;
			gap: 12px;
		}
	}
</style>
