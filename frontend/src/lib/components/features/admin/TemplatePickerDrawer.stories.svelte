<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import TemplatePickerDrawer from './TemplatePickerDrawer.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/TemplatePickerDrawer',
		component: TemplatePickerDrawer,
		tags: ['autodocs'],
		args: {
			open: true,
			onapply: async () => {}
		}
	});
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import type { PermissionRaw } from './rbacModel.js';
	import type { TemplateContentLike } from './roleTemplates.js';

	// ── Synthetic template contents ────────────────────────────────────────
	// No RoleTemplate seed exists (the doctype deploys with no documents), so
	// the drawer is driven entirely through props.
	const salesRep: TemplateContentLike = {
		permissions: [
			{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'create', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'update', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'read', on: 'crm.Contact' }
		] as PermissionRaw[],
		visible_tags: {}
	};
	const employeeBasics: TemplateContentLike = {
		permissions: [
			{ action: 'read', on: 'iam.Account', scope: ['$self'] },
			{ action: 'update', on: 'iam.Account', scope: ['$self'] }
		] as PermissionRaw[],
		visible_tags: {}
	};

	const drawerTemplates = [
		{
			name: 'sales_rep',
			label: 'Sales rep',
			description: 'Works own deals and reads every contact.',
			source: null,
			rightsCount: 4,
			usedBy: 3,
			content: salesRep
		},
		{
			name: 'employee_basics',
			label: 'Employee basics',
			description: 'Sees and edits the own account card.',
			source: null,
			rightsCount: 2,
			usedBy: 5,
			content: employeeBasics
		},
		{
			name: 'auditor',
			label: 'Auditor',
			description: 'Read-only reach across the audit trail.',
			source: { package: 'acme-pack', version: '1.2.0' },
			rightsCount: 1,
			usedBy: 0,
			content: { permissions: [{ action: 'read', on: 'iam.LoginEvent' }] as PermissionRaw[] }
		}
	];

	const applySpy = fn((refs: string[]) => {
		void refs;
	});
</script>

<!--
	Bits UI Dialog portals into `document.body` — the plays query
	`within(document.body)`. The drawer mounts open (open arg), so the rows
	are already on screen when the play starts.
-->

<Story
	name="Groups and package source"
	play={async (_ctx) => {
		const body = within(document.body);
		// The two groups render in order; the packaged template lands under
		// "From packages" with its package name.
		await waitFor(() => expect(body.getByText(m.rbac_picker_group_here())).toBeVisible());
		await expect(body.getByText(m.rbac_picker_group_packages())).toBeVisible();
		await expect(body.getByText('Sales rep')).toBeVisible();
		await expect(body.getByText('Employee basics')).toBeVisible();
		await expect(body.getByText(/acme-pack/)).toBeVisible();
		// Row meta: rights count + used-by (one text node per interpolation).
		const salesMeta = body.getByText('Sales rep').closest('.tpl-row') as HTMLElement;
		await expect(salesMeta).toHaveTextContent(m.rbac_picker_rights({ count: 4 }));
		await expect(salesMeta).toHaveTextContent(m.rbac_picker_used_by({ count: 3 }));
		// The search narrows by label.
		await userEvent.type(body.getByPlaceholderText(m.rbac_picker_search_placeholder()), 'sales');
		await expect(body.getByText('Sales rep')).toBeVisible();
		await expect(body.queryByText('Employee basics')).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 500px;">
			<TemplatePickerDrawer
				open={args.open}
				templates={drawerTemplates}
				selected={[]}
				currentPermissions={[]}
				onapply={args.onapply}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="Tick previews a live diff and apply returns the selection"
	play={async (_ctx) => {
		const body = within(document.body);
		const row = body.getByText('Sales rep').closest('.tpl-row') as HTMLElement;
		await userEvent.click(within(row).getByRole('checkbox'));

		// The diff pill appears against the (empty) current rights: every
		// merged line is added, and none is implied by the empty baseline.
		const pill = await within(row).findByText(
			m.rbac_picker_diff({ added: 4, widened: 4, removed: 0 })
		);
		await expect(pill).toBeVisible();

		// Expanding the pill lists the added lines per doctype.
		await userEvent.click(pill);
		await expect(within(row).getByText('crm.Deal')).toBeVisible();

		// Apply hands the ordered selection back to the host.
		await userEvent.click(body.getByRole('button', { name: m.rbac_picker_apply() }));
		await expect(applySpy).toHaveBeenCalledWith(['sales_rep']);
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 500px;">
			<TemplatePickerDrawer
				open={args.open}
				templates={drawerTemplates}
				selected={[]}
				currentPermissions={[]}
				onapply={applySpy as unknown as (refs: string[]) => void}
			/>
		</div>
	{/snippet}
</Story>
