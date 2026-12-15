<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import RbacEditor from './RbacEditor.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/RbacEditor',
		component: RbacEditor,
		tags: ['autodocs'],
		// A11y backlog (audit 22 — see .storybook/preview.ts): axe violations
		// on this surface (contrast / ARIA structure). Fix, then remove.
		parameters: { a11y: { test: 'todo' } }
	});
</script>

<script lang="ts">
	import { createMockDriver } from '$lib/datasource/mock-seed.js';
	import { expect, within, waitFor, userEvent } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import type { ListItem } from '$lib/datasource/types.js';
	import RbacEditorInner from './RbacEditor.svelte';
	import ConfirmDialog from '../../primitives/surfaces/ConfirmDialog.svelte';
	import type { PermissionRaw, TemplateListItem } from './rbacModel.js';
	import type { RoleTemplateContent, RoleDerivedFrom } from '$lib/iam/content.js';
	import type { VisibleTagsPatch } from '$lib/iam/roleTags.js';

	// A fresh driver per story mount — keeps stories isolated and avoids
	// importing the singleton from `.storybook/preview.ts` (which lives
	// outside `src/` and is brittle to reach via relative paths).
	const driver = createMockDriver();

	type RoleContent = { name?: string; description?: string };
	type RoleListItem = ListItem<RoleContent>;
	type DomainListItem = { id: string; data: Record<string, unknown> };

	let roles = $state<RoleListItem[]>([]);
	let domains = $state<DomainListItem[]>([]);
	let loaded = $state(false);

	// Captured by the RouteGatedActions story's onsave handler and asserted
	// in its play function — one shared binding for the snippet and the play.
	let savedPermissions = $state<PermissionRaw[]>([]);

	// A synthetic `editor` role carrying the seed file's exact permission
	// lines (data/seeds/iam.Roles/documents.yml) — wildcard lines with their
	// `except` carve-outs plus the domain-scoped lines. The WildcardCarveOutsSurvive
	// story mounts it through the `roles` prop so the assertion is independent
	// of which variant the mock driver serves for the shared `iam.Roles.editor` id.
	const editorPermissions: PermissionRaw[] = [
		{
			action: 'create',
			on: '*.*',
			except: [
				'core.DocType',
				'core.DocumentView',
				'core.DomainEditor',
				'core.SchematicLayout',
				'core.SystemSettings',
				'iam.OIDCProvider'
			]
		},
		{
			action: 'update',
			on: '*.*',
			except: [
				'core.Domain',
				'core.DocType',
				'core.DocumentView',
				'core.DomainEditor',
				'core.SchematicLayout',
				'core.SystemSettings',
				'iam.OIDCProvider',
				'core.Webhook'
			]
		},
		{
			action: 'delete',
			on: '*.*',
			except: [
				'core.Domain',
				'core.DocType',
				'core.DocumentView',
				'core.DomainEditor',
				'core.SchematicLayout',
				'core.SystemSettings',
				'iam.OIDCProvider',
				'core.Webhook'
			]
		},
		{
			action: 'read',
			on: '*.*',
			except: ['core.SystemSettings', 'iam.OIDCProvider', 'core.Webhook']
		},
		{ action: 'update', on: 'core.Domain', scope: ['$domain_editor'] },
		{ action: 'delete', on: 'core.Domain', scope: ['$domain_editor_draft'] },
		{ action: 'create', on: 'core.DocType', scope: ['$domain_editor'] },
		{ action: 'update', on: 'core.DocType', scope: ['$domain_editor'] },
		{ action: 'delete', on: 'core.DocType', scope: ['$domain_editor'] },
		{ action: 'create', on: 'core.DocumentView', scope: ['$domain_editor'] },
		{ action: 'update', on: 'core.DocumentView', scope: ['$domain_editor'] },
		{ action: 'delete', on: 'core.DocumentView', scope: ['$domain_editor'] },
		{ action: 'create', on: 'core.SchematicLayout', scope: ['$domain_editor'] },
		{ action: 'update', on: 'core.SchematicLayout', scope: ['$domain_editor'] },
		{ action: 'read', on: 'core.Webhook', scope: ['$mine'] },
		{ action: 'update', on: 'core.Webhook', scope: ['$mine'] },
		{ action: 'delete', on: 'core.Webhook', scope: ['$mine'] }
	];
	const carveOutRoles = [
		{
			id: 'iam.Roles.editor',
			data: {
				name: 'editor',
				description: 'Synthetic editor role for the carve-out round trip.',
				visible_tags: ['default'],
				permissions: editorPermissions
			}
		}
	];

	// Synthetic roles for the connectivity-strip stories — mounted through the
	// `roles` prop (same pattern as the carve-out role) so channel state and
	// budget are explicit per story, independent of the mock driver's seeds.
	const connectivityRoles = [
		{
			id: 'iam.Roles.powered',
			data: {
				name: 'powered',
				description: 'Synthetic role with three channels and a token cap.',
				visible_tags: ['default'],
				connectivity: ['mcp', 'api', 'assistant'],
				assistant_token_budget: 500000,
				permissions: []
			}
		}
	];
	const browserOnlyRoles = [
		{
			id: 'iam.Roles.browser_only',
			data: {
				name: 'browser_only',
				description: 'Synthetic browser-only role — no channels, no cap.',
				visible_tags: ['default'],
				connectivity: [],
				permissions: []
			}
		}
	];

	// ── Role-template harness ──────────────────────────────────────────
	// Synthetic templates mounted through the `templates` prop (the mock
	// driver has no RoleTemplate seed, and adding one would deploy it). The
	// composed role follows two of them; the derived role carries the
	// `derived_from` provenance the detach flow writes.
	const salesRepPermissions: PermissionRaw[] = [
		{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
		{ action: 'create', on: 'crm.Deal', scope: ['$mine'] },
		{ action: 'update', on: 'crm.Deal', scope: ['$mine'] },
		{ action: 'read', on: 'crm.Contact' }
	];
	const employeeBasicsPermissions: PermissionRaw[] = [
		{ action: 'read', on: 'iam.Account', scope: ['$self'] },
		{ action: 'update', on: 'iam.Account', scope: ['$self'] }
	];
	const salesManagerPermissions: PermissionRaw[] = [
		{ action: 'read', on: 'crm.Deal' },
		{ action: 'update', on: 'crm.Deal' },
		{ action: 'delete', on: 'crm.Deal', scope: ['$mine'] }
	];

	function templateItem(
		name: string,
		label: string,
		description: string,
		permissions: PermissionRaw[],
		mid: string
	): TemplateListItem {
		const data: RoleTemplateContent = { name, label, description, permissions, visible_tags: {} };
		return { data, meta: { id: `iam.RoleTemplate.${name}`, mid } };
	}

	const harnessTemplates: TemplateListItem[] = [
		templateItem(
			'sales_rep',
			'Sales rep',
			'Works own deals and reads every contact.',
			salesRepPermissions,
			'mid-sales-rep-v1'
		),
		templateItem(
			'employee_basics',
			'Employee basics',
			'Sees and edits the own account card.',
			employeeBasicsPermissions,
			'mid-employee-v1'
		),
		templateItem(
			'sales_manager',
			'Sales manager',
			'Full reach on the pipeline the team works.',
			salesManagerPermissions,
			'mid-manager-v2'
		)
	];
	const harnessTemplateMidByName = new Map(
		harnessTemplates.map((t) => [t.data.name as string, t.meta.mid as string])
	);

	type HarnessRoleData = {
		name?: string;
		description?: string;
		visible_tags?: unknown;
		permissions?: PermissionRaw[];
		template_refs?: string[];
		derived_from?: RoleDerivedFrom | null;
	};
	function harnessRole(id: string, data: HarnessRoleData) {
		return { id, data };
	}

	const composedRole = harnessRole('iam.Roles.field_sales', {
		name: 'field_sales',
		description: 'Composed from the sales templates.',
		template_refs: ['sales_rep', 'employee_basics']
	});

	const derivedRole = harnessRole('iam.Roles.ex_sales', {
		name: 'ex_sales',
		description: 'Was composed from templates, then made custom.',
		permissions: [
			{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'create', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'read', on: 'crm.Contact' },
			{ action: 'read', on: 'iam.Account', scope: ['$self'] }
		],
		visible_tags: { '*.*': ['default'] },
		derived_from: {
			refs: ['sales_rep', 'employee_basics'],
			revisions: { sales_rep: 'mid-sales-rep-OLD', employee_basics: 'mid-employee-v1' },
			detached_at: '2026-12-03T10:00:00Z',
			detached_by: 'acc_yacine'
		} as unknown as RoleDerivedFrom
	});

	// ── Rebuild harness ─────────────────────────────────────────
	// A mutable copy of the derived role for the rebuild story: the mock
	// host handler writes the persisted `template_refs` into it (the same
	// effect the real host's PATCH + list refresh has), so the editor
	// re-baselines composed from the refreshed prop once the save
	// resolves. The play resets it, so a retry starts from the pristine
	// custom role. The capture mirrors `savedPermissions` above.
	const rebuildRoles = $state([harnessRole(derivedRole.id, { ...derivedRole.data })]);
	let savedRebuildRefs = $state<string[]>([]);

	// ── Save-as-template follow harness ─────────────────────────
	// Mutable copies the follow story's mock host handler writes into:
	// it appends the created template and PATCHes the role's
	// `template_refs` — the same effect the real host's create + PATCH
	// + list refresh has. The editor must re-baseline from the
	// refreshed props (F11-06): the stale workingRefs would hold a
	// false dirty flag, and a Save click would detach the fresh
	// follow. The play resets both, so a retry starts clean.
	const followRoles = $state([
		harnessRole('iam.Roles.pipeline_viewer', {
			name: 'pipeline_viewer',
			description: 'Custom role that will follow the template created from it.',
			permissions: salesRepPermissions,
			visible_tags: { '*.*': ['default'] }
		})
	]);
	const followTemplates: TemplateListItem[] = $state([...harnessTemplates]);

	$effect(() => {
		(async () => {
			const [r, d] = await Promise.all([
				driver.domain('iam').doctype('Roles').list(),
				driver.domain('core').doctype('Domain').list()
			]);
			roles = r.data as RoleListItem[];
			domains = d.data.map((item) => ({ id: item.meta.id, data: item.data }));
			loaded = true;
		})();
	});

	// ── QA harness (F04-N4, F11-N1) ─────────────────────────────
	// A role identity carries `meta.mid` (the last mutation id). The editor
	// re-baselines on the identity, so a same-name recreate (a new mid) must
	// drop the stale baseline (F04-N4). The tag story asserts the merge-patch
	// shape of a `visible_tags` save (F11-N1).
	type QaRole = { id: string; data: HarnessRoleData; meta: { id: string; mid: string } };
	function qaRole(id: string, data: HarnessRoleData, mid: string): QaRole {
		return { id, data, meta: { id, mid } };
	}

	const clerkRole = (permissions: PermissionRaw[], mid: string): QaRole =>
		qaRole(
			'iam.Roles.clerk',
			{
				name: 'clerk',
				description: 'Clerk role.',
				permissions,
				visible_tags: { '*.*': ['default'] }
			},
			mid
		);
	const recreateRoles = $state<QaRole[]>([
		clerkRole([{ action: 'read', on: 'crm.Deal' }], 'mid-clerk-v1')
	]);

	const tagRole = (): QaRole =>
		qaRole(
			'iam.Roles.tag_clerk',
			{
				name: 'tag_clerk',
				description: 'Clerk with a finance tag entry on deals.',
				permissions: [{ action: 'read', on: 'crm.Deal' }],
				visible_tags: { '*.*': ['default'], 'crm.Deal': ['finance'] }
			},
			'mid-tag-clerk-v1'
		);
	const tagRoles = $state<QaRole[]>([tagRole()]);
	let savedTags = $state<VisibleTagsPatch | null>(null);
</script>

<Story
	name="Default"
	args={{ selectedRoleId: '' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// No role selected: the domain selector must be hidden and no doctype
		// tree rendered, so the user is not confused by an inactive editor.
		await expect(
			canvas.getByText('Pick a role to edit its per-doctype permissions.')
		).toBeVisible();
		await expect(
			canvas.queryByPlaceholderText('Filter domains and doctypes…')
		).not.toBeInTheDocument();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					{roles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading role + domain data…</p>
		{/if}
	{/snippet}
</Story>

<Story
	name="ViewerRole"
	args={{ selectedRoleId: 'viewer' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// A role is selected: the domain selector appears so permissions can be
		// edited against the live doctype registry.
		await expect(canvas.getByPlaceholderText('Filter domains and doctypes…')).toBeVisible();
		// The grid exposes tree semantics — one tree, expanded treeitems within.
		await expect(canvas.getByRole('tree', { name: m.admin_tree_aria() })).toBeVisible();
		expect(canvas.getAllByRole('treeitem').length).toBeGreaterThan(0);
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					{roles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<Story name="EditorRole" args={{ selectedRoleId: 'editor' }}>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					{roles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<Story name="AdminRole" args={{ selectedRoleId: 'admin' }}>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					{roles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- B-87 — route-gated named actions (the IAM operator actions) must be
	grantable from the editor, not only via REST. The viewer role carries no
	doctype-scoped lines (its wildcard read loads under the `*.*` key, which
	matches no tree row), so the grant starts from a clean row. -->
<Story
	name="RouteGatedActions"
	args={{ selectedRoleId: 'viewer' }}
	play={async ({ canvasElement }) => {
		savedPermissions = [];
		const canvas = within(canvasElement);

		// Expand the whole tree so the iam domain's rows are rendered.
		await userEvent.click(canvas.getByRole('button', { name: 'Expand all' }));

		// The iam.Account row renders one picker per grantable action —
		// including the two route-gated operator actions.
		const accountName = await canvas.findByText('Account', { selector: '.node-name' });
		const accountRow = within(accountName.closest('.node-row') as HTMLElement);
		await expect(accountRow.getByText('Provision Credentials')).toBeVisible();
		await expect(accountRow.getByText('Mfa Disable')).toBeVisible();

		// Grant provision_credentials unrestricted via its own picker.
		const label = accountRow.getByText('Provision Credentials');
		const cell = label.closest('.node-action') as HTMLElement;
		const trigger = cell.querySelector('.scope-select button');
		if (!trigger) throw new Error('provision_credentials picker trigger not found');
		await userEvent.click(trigger);
		// Bits UI opens the dropdown on a later tick than the click returns.
		await expect(trigger).toHaveAttribute('data-state', 'open');
		await userEvent.click(await within(document.body).findByRole('option', { name: 'All' }));

		// Save and assert the wire payload carries the named-action line —
		// the exact line the ticket used to require REST for.
		await userEvent.click(canvas.getByRole('button', { name: 'Save' }));
		await waitFor(() => {
			const line = savedPermissions.find(
				(p) => p.action === 'provision_credentials' && p.on === 'iam.Account'
			);
			expect(line).toEqual({ action: 'provision_credentials', on: 'iam.Account' });
		});
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					{roles}
					{domains}
					selectedRoleId={args.selectedRoleId}
					onsave={async (_roleId, payload) => {
						savedPermissions = payload.permissions ?? [];
					}}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- The connectivity strip mirrors the role's programmatic powers above the
		grants tree: every channel shows its on/off state, and the assistant token
		cap renders when the assistant channel is open. -->
<Story
	name="ConnectivityStrip"
	args={{ selectedRoleId: 'powered' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// All four vocabulary channels render above the tree.
		await expect(canvas.getByText('mcp', { selector: '.rbac-channel' })).toBeVisible();
		await expect(canvas.getByText('webhook', { selector: '.rbac-channel' })).toBeVisible();
		await expect(canvas.getByText('api', { selector: '.rbac-channel' })).toBeVisible();
		await expect(canvas.getByText('assistant', { selector: '.rbac-channel' })).toBeVisible();
		// State is observable through each chip's title (on vs off).
		await expect(canvas.getByText('mcp', { selector: '.rbac-channel' })).toHaveAttribute(
			'title',
			m.admin_connectivity_channel_on()
		);
		await expect(canvas.getByText('webhook', { selector: '.rbac-channel' })).toHaveAttribute(
			'title',
			m.admin_connectivity_channel_off()
		);
		// The assistant channel is open and the role carries a cap — it renders.
		await expect(canvas.getByText('budget: 500000 tokens')).toBeVisible();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={connectivityRoles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- A browser-only role (empty connectivity) shows every channel off, and no
		token cap renders — the assistant door is shut, so the budget is moot. -->
<Story
	name="ConnectivityStripBrowserOnly"
	args={{ selectedRoleId: 'browser_only' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		for (const name of ['mcp', 'webhook', 'api', 'assistant']) {
			const chip = canvas.getByText(name, { selector: '.rbac-channel' });
			await expect(chip).toBeVisible();
			await expect(chip).toHaveAttribute('title', m.admin_connectivity_channel_off());
		}
		await expect(canvas.queryByText(/^budget:/)).not.toBeInTheDocument();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={browserOnlyRoles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- B-350 — a save rewrites the whole `permissions` array. The editor renders
		no row for wildcard `*.*` lines, but the seeded roles carry their `except`
		carve-outs on exactly those lines. An edit plus save must keep every
		carve-out line, byte-identical.

		The role mounts through the `roles` prop, not the mock driver: the driver
		merges seed and fixture documents by id, and the fixture variant of the
		`editor` role (data/fixtures/iam.facet-domain) carries bare wildcard lines
		without carve-outs and would replace the seeded one. -->
<Story
	name="WildcardCarveOutsSurvive"
	args={{ selectedRoleId: 'editor' }}
	play={async ({ canvasElement }) => {
		savedPermissions = [];
		const canvas = within(canvasElement);

		// Expand the tree and set one unrelated picker, so the role is dirty.
		await userEvent.click(canvas.getByRole('button', { name: 'Expand all' }));
		const accountName = await canvas.findByText('Account', { selector: '.node-name' });
		const accountRow = within(accountName.closest('.node-row') as HTMLElement);
		const label = accountRow.getByText('Provision Credentials');
		const cell = label.closest('.node-action') as HTMLElement;
		const trigger = cell.querySelector('.scope-select button');
		if (!trigger) throw new Error('provision_credentials picker trigger not found');
		await userEvent.click(trigger);
		// Bits UI opens the dropdown on a later tick than the click returns.
		await expect(trigger).toHaveAttribute('data-state', 'open');
		await userEvent.click(await within(document.body).findByRole('option', { name: 'All' }));

		// Save: the payload must still carry every wildcard carve-out line.
		await userEvent.click(canvas.getByRole('button', { name: 'Save' }));
		await waitFor(() => {
			expect(savedPermissions).toContainEqual({
				action: 'create',
				on: '*.*',
				except: [
					'core.DocType',
					'core.DocumentView',
					'core.DomainEditor',
					'core.SchematicLayout',
					'core.SystemSettings',
					'iam.OIDCProvider'
				]
			});
			expect(savedPermissions).toContainEqual({
				action: 'update',
				on: '*.*',
				except: [
					'core.Domain',
					'core.DocType',
					'core.DocumentView',
					'core.DomainEditor',
					'core.SchematicLayout',
					'core.SystemSettings',
					'iam.OIDCProvider',
					'core.Webhook'
				]
			});
			expect(savedPermissions).toContainEqual({
				action: 'delete',
				on: '*.*',
				except: [
					'core.Domain',
					'core.DocType',
					'core.DocumentView',
					'core.DomainEditor',
					'core.SchematicLayout',
					'core.SystemSettings',
					'iam.OIDCProvider',
					'core.Webhook'
				]
			});
			expect(savedPermissions).toContainEqual({
				action: 'read',
				on: '*.*',
				except: ['core.SystemSettings', 'iam.OIDCProvider', 'core.Webhook']
			});
		});
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={carveOutRoles}
					{domains}
					selectedRoleId={args.selectedRoleId}
					onsave={async (_roleId, payload) => {
						savedPermissions = payload.permissions ?? [];
					}}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- A composed role renders the live merge of its templates: the gold
		"Built from" strip with one chip per template, origin dots on every
		touched cell, and read-only tag editors. Touching any control opens the
		amber detach bar; confirming turns the editor into a dirty custom role
		whose save writes the rights (the backend detaches server-side). -->
<Story
	name="ComposedRole"
	args={{ selectedRoleId: 'field_sales' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const body = within(document.body);

		// The mode badge reads Composed.
		await canvas.findByText(m.rbac_mode_composed());
		await expect(canvas.getByText(m.rbac_mode_composed())).toBeVisible();

		// The Built-from strip carries one chip per template, with its label,
		// its rights count, and a remove control.
		await expect(canvas.getByText(m.rbac_built_from())).toBeVisible();
		await expect(canvas.getByText('Sales rep')).toBeVisible();
		await expect(canvas.getByText('Employee basics')).toBeVisible();
		await expect(canvas.getByText(m.rbac_chip_rights({ count: 4 }))).toBeVisible();
		await expect(canvas.getByText(m.rbac_chip_rights({ count: 2 }))).toBeVisible();

		// The merged grant renders with origin dots on the touched rows.
		await userEvent.click(canvas.getByRole('button', { name: 'Expand all' }));
		const dealName = await canvas.findByText('Deal', { selector: '.node-name' });
		const dealRow = within(dealName.closest('.node-row') as HTMLElement);
		// Origin dots are colour spans, not text — count them.
		expect(
			(dealName.closest('.node-row') as HTMLElement).querySelectorAll('.scope-dot').length
		).toBeGreaterThan(0);

		// A rights touch opens the amber detach bar instead of editing.
		const readLabel = dealRow.getByText('Read', { exact: true });
		const readCell = readLabel.closest('.node-action') as HTMLElement;
		const trigger = readCell.querySelector('.scope-select-trigger');
		if (!trigger) throw new Error('scope trigger not found');
		await userEvent.click(trigger);
		await expect(canvas.getByRole('alert')).toBeVisible();
		await expect(canvas.getByText(m.rbac_bar_title({ count: 2 }))).toBeVisible();

		// Cancel keeps the composed role.
		await userEvent.click(canvas.getByRole('button', { name: m.common_cancel() }));
		await expect(canvas.queryByRole('alert')).not.toBeInTheDocument();
		await expect(canvas.getByText(m.rbac_mode_composed())).toBeVisible();

		// Confirming the bar makes it a dirty custom role.
		await userEvent.click(trigger);
		await userEvent.click(canvas.getByRole('button', { name: m.rbac_make_custom() }));
		const badge = canvas.getByText(m.rbac_mode_custom_unsaved());
		await expect(badge).toBeVisible();
		await expect(canvas.getByRole('button', { name: m.rbac_save_as_custom() })).toBeVisible();

		// Discard returns to the composed role.
		await userEvent.click(canvas.getByRole('button', { name: m.admin_discard_button() }));
		const confirmDialog = await body.findByRole('dialog');
		await userEvent.click(
			within(confirmDialog).getByRole('button', { name: m.admin_discard_button() })
		);
		await expect(canvas.getByText(m.rbac_mode_composed())).toBeVisible();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={[composedRole]}
					{domains}
					templates={harnessTemplates}
					templateMidByName={harnessTemplateMidByName}
					accountNames={new Map([['acc_yacine', 'Yacine']])}
					selectedRoleId={args.selectedRoleId}
				/>
				<ConfirmDialog />
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- The degraded mode (F04-N1): the host could not load the iam.RoleTemplate
		list (a missing read grant or a failed fetch). The page stays usable —
		the strip keeps the ref chips (labelled by their raw template names, the
		only data the role document itself carries) but the per-template rights
		counts and the add control hide, so the missing documents never read as
		"0 rights". The host renders the explanatory banner. -->
<Story
	name="TemplatesUnavailable"
	args={{ selectedRoleId: 'field_sales' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// The composed mode and the strip still render — the role document
		// names its templates regardless of the template list.
		await canvas.findByText(m.rbac_mode_composed());
		await expect(canvas.getByText(m.rbac_built_from())).toBeVisible();
		await expect(canvas.getByText('sales_rep')).toBeVisible();
		await expect(canvas.getByText('employee_basics')).toBeVisible();

		// The rights counts hide — the merge is not in hand, so "0 rights"
		// would be wrong data. Nothing else renders the chip-rights text.
		expect(canvas.queryByText(m.rbac_chip_rights({ count: 0 }))).not.toBeInTheDocument();

		// The add control hides — the picker would list nothing.
		await expect(
			canvas.queryByRole('button', { name: m.rbac_add_template() })
		).not.toBeInTheDocument();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={[composedRole]}
					{domains}
					templates={[]}
					templateMidByName={new Map()}
					accountNames={new Map()}
					templatesUnavailable
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- A custom role that came from templates carries its provenance strip:
		what it was derived from, when and by whom it detached, and a stale
		warning when a source template changed since. Rebuild confirms first —
		the custom rights are replaced by the merged template rights — then
		persists the composition at once, so no unsaved draft remains for the
		leave gate to discard (REBUILD-CONFIRM-01). -->
<Story
	name="CustomDerivedRole"
	args={{ selectedRoleId: 'ex_sales' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const body = within(document.body);

		// A retry re-runs against the previous attempt's side effects —
		// start from the pristine custom role and an empty capture.
		rebuildRoles[0].data = { ...derivedRole.data };
		savedRebuildRefs = [];

		// The provenance strip: label, derivation text, stale warning, actions.
		await expect(canvas.getByText(m.rbac_custom_strip())).toBeVisible();
		await expect(
			canvas.getByText(
				m.rbac_derived_from({ names: 'Sales rep + Employee basics' }) +
					m.rbac_detached_when({ when: 'Dec 3, 2026' }) +
					m.rbac_detached_by({ by: 'Yacine' }),
				{ exact: false }
			)
		).toBeVisible();
		await expect(canvas.getByText(m.rbac_stale_warning({ names: 'Sales rep' }))).toBeVisible();
		await expect(canvas.getByRole('button', { name: m.rbac_compare() })).toBeVisible();
		await expect(canvas.getByRole('button', { name: m.rbac_rebuild() })).toBeVisible();

		// The mode badge reads Custom (not composed, not unsaved yet).
		await expect(canvas.getByText(m.rbac_mode_custom())).toBeVisible();

		// Rebuild asks first: the dialog names the cost (the custom rights,
		// committed or hand-edited, are replaced by the merge).
		await userEvent.click(canvas.getByRole('button', { name: m.rbac_rebuild() }));
		const confirmDialog = await body.findByRole('dialog');
		await expect(within(confirmDialog).getByText(m.rbac_rebuild_confirm_title())).toBeVisible();
		expect(savedRebuildRefs).toEqual([]); // nothing persisted before the answer

		// Cancel keeps the custom role untouched.
		await userEvent.click(within(confirmDialog).getByRole('button', { name: m.common_cancel() }));
		await expect(canvas.getByText(m.rbac_mode_custom())).toBeVisible();

		// Confirming rebuilds for real: the save carries the template refs
		// and the editor re-baselines composed and clean — Save and Discard
		// sit disabled, nothing unsaved for the leave gate to discard.
		await userEvent.click(canvas.getByRole('button', { name: m.rbac_rebuild() }));
		const rebuildDialog = await body.findByRole('dialog');
		await userEvent.click(
			within(rebuildDialog).getByRole('button', { name: m.rbac_rebuild_confirm_button() })
		);
		await expect(canvas.getByText(m.rbac_built_from())).toBeVisible();
		await expect(canvas.getByText(m.rbac_mode_composed())).toBeVisible();
		await expect(canvas.getByRole('button', { name: m.common_save() })).toBeDisabled();
		await expect(canvas.getByRole('button', { name: m.admin_discard_button() })).toBeDisabled();
		await expect(savedRebuildRefs).toEqual(['sales_rep', 'employee_basics']);
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={rebuildRoles}
					{domains}
					templates={harnessTemplates}
					templateMidByName={harnessTemplateMidByName}
					accountNames={new Map([['acc_yacine', 'Yacine']])}
					selectedRoleId={args.selectedRoleId}
					onsave={async (_roleId, payload) => {
						// Replays the host's saveRole: PATCH the role with the new
						// template_refs and refresh — here the mock store is the
						// prop itself. The editor reads the refreshed serverRefs
						// when this resolves.
						savedRebuildRefs = payload.template_refs ?? [];
						rebuildRoles[0].data = { ...rebuildRoles[0].data, template_refs: savedRebuildRefs };
					}}
				/>
				<ConfirmDialog />
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- F11-06: save-as-template with "make this role follow it" moves the
		server refs under the same selected role id, so the role-switch
		effect does not re-run. The editor must re-baseline from the
		refreshed role: the mode flips to Composed with no unsaved edits.
		Before the fix the stale workingRefs armed a false dirty state — the
		leave dialog fired with zero editor keystrokes, and a Save click
		sent `template_refs: []` and detached the fresh follow. -->
<Story
	name="SaveAsTemplateFollowRebaselines"
	args={{ selectedRoleId: 'pipeline_viewer' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const body = within(document.body);

		// A retry re-runs against the previous attempt's side effects —
		// start from the pristine custom role and template list.
		followRoles[0].data.template_refs = [];
		followTemplates.length = 0;
		followTemplates.push(...harnessTemplates);

		// The custom role renders; Save as template is available.
		await canvas.findByText(m.rbac_mode_custom());
		await userEvent.click(canvas.getByRole('button', { name: m.rbac_save_as_template() }));

		// Fill the dialog: name, label, description, tick follow, confirm.
		await waitFor(() => expect(body.getByText(m.rbac_new_template())).toBeVisible());
		await userEvent.type(body.getByPlaceholderText('sales_rep'), 'pipeline_viewer_tpl');
		await userEvent.type(
			body.getByLabelText(m.rbac_template_label(), { exact: false }),
			'Pipeline viewer'
		);
		await userEvent.type(
			body.getByPlaceholderText(m.rbac_new_template_desc_placeholder()),
			'Pipeline viewer rights'
		);
		await userEvent.click(body.getByRole('checkbox'));
		await userEvent.click(body.getByRole('button', { name: m.rbac_create_template_button() }));

		// The dialog closes on success.
		await waitFor(() => {
			expect(body.queryByText(m.rbac_new_template())).toBeNull();
		});

		// The editor re-baselined from the refreshed role: composed, with
		// no unsaved edits. Save and Discard sit disabled — a Save click
		// here would detach the role from the template it just started to
		// follow.
		await expect(canvas.getByText(m.rbac_mode_composed())).toBeVisible();
		await expect(canvas.getByText(m.rbac_built_from())).toBeVisible();
		await expect(canvas.getByRole('button', { name: m.common_save() })).toBeDisabled();
		await expect(canvas.getByRole('button', { name: m.admin_discard_button() })).toBeDisabled();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={followRoles}
					{domains}
					templates={followTemplates}
					templateMidByName={harnessTemplateMidByName}
					accountNames={new Map()}
					selectedRoleId={args.selectedRoleId}
					onsavetemplate={async (payload, rights) => {
						// Replays the host's saveAsTemplate: create the template,
						// PATCH the role on follow, refresh the lists — here the
						// mock store is the props themselves. The editor reads
						// the refreshed serverRefs when this resolves.
						followTemplates.push(
							templateItem(
								payload.name,
								payload.label,
								payload.description,
								rights.permissions,
								'mid-pipeline-viewer-v1'
							)
						);
						if (payload.follow) followRoles[0].data.template_refs = [payload.name];
						return null;
					}}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- F04-N4: the roles editor re-baselines its working copy only when the
	selected role NAME changes. A role deleted out of band and recreated
	under the same name keeps the name but gets a new `meta.mid`, so a
	name-only key keeps the deleted role's rights as the baseline and the
	matrix renders them as active. The editor must key the baseline on the
	role identity (name + mid). -->
<Story
	name="SameNameRecreateRebaselines"
	args={{ selectedRoleId: 'clerk' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// A retry re-runs against the previous attempt's side effects —
		// start from the original role, with its grant.
		recreateRoles[0] = clerkRole([{ action: 'read', on: 'crm.Deal' }], 'mid-clerk-v1');

		// Expand every row so the Deal row stays in the DOM after the
		// re-baseline drops its grant.
		await userEvent.click(canvas.getByRole('button', { name: m.admin_expand_all() }));

		const readStatus = () => {
			const dealName = canvas.getByText('Deal', { selector: '.node-name' });
			const row = dealName.closest('.node-row') as HTMLElement;
			const readLabel = within(row).getByText('Read', { exact: true });
			const cell = readLabel.closest('.node-action') as HTMLElement;
			return cell.querySelector('.scope-select')?.getAttribute('data-status');
		};

		// The deleted role's grant renders as active.
		await waitFor(() => expect(readStatus()).toBe('all'));

		// Out-of-band delete + same-name recreate with an empty rights set.
		recreateRoles[0] = clerkRole([], 'mid-clerk-v2');

		// The editor re-baselined on the new identity: the phantom grant is
		// gone and the working copy is clean.
		await waitFor(() => expect(readStatus()).toBe('none'));
		await expect(canvas.getByRole('button', { name: m.common_save() })).toBeDisabled();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={recreateRoles}
					{domains}
					selectedRoleId={args.selectedRoleId}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- F11-N1: removing a per-doctype tag entry is a silent no-op when the save
	omits the key — the document update is an RFC 7386 merge patch, so an
	omitted key keeps its stored entry. The save must send an explicit
	`null` for every removed entry. -->
<Story
	name="RemovedDoctypeTagSendsNull"
	args={{ selectedRoleId: 'tag_clerk' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// A retry re-runs against the previous attempt's side effects.
		savedTags = null;
		tagRoles[0] = tagRole();

		await userEvent.click(canvas.getByRole('button', { name: m.admin_expand_all() }));

		const dealName = await canvas.findByText('Deal', { selector: '.node-name' });
		const row = dealName.closest('.node-row') as HTMLElement;
		const rowScope = within(row);

		// Open the per-doctype tag editor and remove the `finance` chip.
		await userEvent.click(rowScope.getByRole('button', { name: m.rbac_tag_edit_this_doctype() }));
		await userEvent.click(
			rowScope.getByRole('button', { name: m.rbac_tag_remove_aria({ tag: 'finance' }) })
		);

		// Save: the payload must carry an explicit null for the removed key.
		await userEvent.click(canvas.getByRole('button', { name: m.common_save() }));
		await waitFor(() => expect(savedTags).not.toBeNull());
		expect(savedTags?.['crm.Deal']).toBeNull();
		expect(savedTags?.['*.*']).toEqual(['default']);
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="min-height: 80vh">
				<RbacEditorInner
					registry={driver.doctypeDefinitions}
					roles={tagRoles}
					{domains}
					selectedRoleId={args.selectedRoleId}
					onsave={async (_name, payload) => {
						savedTags = payload.visible_tags ?? null;
					}}
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>
