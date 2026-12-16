<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import TemplateImpactDialog from './TemplateImpactDialog.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/TemplateImpactDialog',
		component: TemplateImpactDialog,
		tags: ['autodocs'],
		args: {
			open: true,
			onconfirm: async () => {}
		}
	});
</script>

<script lang="ts">
	import { expect, within, userEvent, fn } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import type { TemplateImpact } from '$lib/iam/roleTemplateApi.js';

	// A dry-run response with one widening role and one unchanged role —
	// the two rows the impact dialog must tell apart (§7.3).
	const impact: TemplateImpact = {
		template: 'sales_rep',
		roles: [
			{
				role: 'iam.Roles.field_sales',
				members: 9,
				lines_added: [{ action: 'delete', on: 'crm.Deal', scope: ['$mine'] }],
				lines_removed: [],
				tags_added: [],
				tags_removed: [],
				widens: true
			},
			{
				role: 'iam.Roles.sales_manager',
				members: 4,
				lines_added: [],
				lines_removed: [],
				tags_added: [],
				tags_removed: [],
				widens: false
			}
		]
	};

	const confirmSpy = fn(() => {});
</script>

<!--
	Bits UI Dialog portals into `document.body` — the plays query
	`within(document.body)`. The dialog mounts open (open arg).
-->

<Story
	name="Impact rows with widens and no-change"
	play={async (_ctx) => {
		const body = within(document.body);
		// Title + summary: two roles, thirteen members in total.
		await expect(body.getByText(m.rbac_impact_title({ name: 'Sales rep' }))).toBeVisible();
		await expect(body.getByText(m.rbac_impact_desc({ roles: 2, members: 13 }))).toBeVisible();

		// Per-role rows: humanized names, member counts, line deltas, effect.
		await expect(body.getByText('Field Sales')).toBeVisible();
		await expect(body.getByText('Sales Manager')).toBeVisible();
		await expect(
			body.getByText(m.rbac_impact_change_summary({ added: 1, removed: 0 }))
		).toBeVisible();
		await expect(
			body.getByText(m.rbac_impact_change_summary({ added: 0, removed: 0 }))
		).toBeVisible();
		await expect(body.getByText(m.rbac_impact_widens())).toBeVisible();
		await expect(body.getByText(m.rbac_impact_no_change())).toBeVisible();

		// The confirm button carries the affected-role count.
		await expect(
			body.getByRole('button', { name: m.rbac_impact_confirm({ roles: 2 }) })
		).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<TemplateImpactDialog
				open={args.open}
				templateLabel="Sales rep"
				{impact}
				onconfirm={args.onconfirm}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="Expand shows the added line, confirm fires"
	play={async (_ctx) => {
		const body = within(document.body);

		// Expanding the changed role lists the added line.
		await userEvent.click(
			body.getByRole('button', { name: m.rbac_impact_change_summary({ added: 1, removed: 0 }) })
		);
		await expect(body.getAllByText('delete crm.Deal — $mine').length).toBeGreaterThan(0);

		// Confirm hands the decision back to the host (the template write).
		await userEvent.click(body.getByRole('button', { name: m.rbac_impact_confirm({ roles: 2 }) }));
		await expect(confirmSpy).toHaveBeenCalledTimes(1);
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<TemplateImpactDialog
				open={args.open}
				templateLabel="Sales rep"
				{impact}
				onconfirm={confirmSpy as unknown as () => void}
			/>
		</div>
	{/snippet}
</Story>
