<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import TemplateDeleteDialog from './TemplateDeleteDialog.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/TemplateDeleteDialog',
		component: TemplateDeleteDialog,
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

	// Two composed roles still follow the template (§7.4).
	const referencingRoles = [
		{ name: 'iam.Roles.field_sales', members: 9 },
		{ name: 'iam.Roles.sales_manager', members: 4 }
	];

	const confirmSpy = fn((mode: 'detach' | 'remove') => {
		void mode;
	});
</script>

<!--
	Bits UI Dialog portals into `document.body` — the plays query
	`within(document.body)`. The dialog mounts open (open arg).
-->

<Story
	name="In-use delete offers the two resolutions"
	play={async (_ctx) => {
		const body = within(document.body);
		// Title + who is affected.
		await expect(body.getByText(m.rbac_delete_title({ name: 'Sales rep' }))).toBeVisible();
		await expect(body.getByText(m.rbac_delete_in_use({ roles: 2, members: 13 }))).toBeVisible();
		await expect(body.getByText('Field Sales')).toBeVisible();
		await expect(body.getByText(m.rbac_delete_members({ count: 9 }))).toBeVisible();

		// Both choices render; detach is the default.
		const detach = body.getByRole('radio', { name: /Detach them/ }) as HTMLInputElement;
		const remove = body.getByRole('radio', { name: /Remove it from them/ }) as HTMLInputElement;
		await expect(detach.checked).toBe(true);
		await expect(remove.checked).toBe(false);
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<TemplateDeleteDialog
				open={args.open}
				templateLabel="Sales rep"
				{referencingRoles}
				onconfirm={args.onconfirm}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="Confirm carries the chosen resolution"
	play={async (_ctx) => {
		const body = within(document.body);

		// Picking "remove" flips the radio and the Delete click reports it.
		await userEvent.click(body.getByText(m.rbac_delete_remove_label()));
		await userEvent.click(body.getByRole('button', { name: m.common_delete() }));
		await expect(confirmSpy).toHaveBeenCalledWith('remove');
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<TemplateDeleteDialog
				open={args.open}
				templateLabel="Sales rep"
				{referencingRoles}
				onconfirm={confirmSpy as unknown as (mode: 'detach' | 'remove') => void}
			/>
		</div>
	{/snippet}
</Story>
