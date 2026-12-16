<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import NewTemplateDialog from './NewTemplateDialog.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/NewTemplateDialog',
		component: NewTemplateDialog,
		tags: ['autodocs'],
		args: {
			open: true,
			oncreate: async () => null
		}
	});
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';

	// Records the full create payload — the follow flag matters for the
	// roles-editor entry (§8.6).
	const createSpy = fn(
		async (
			_name: string,
			_label: string,
			_description: string,
			_follow: boolean
		): Promise<string | { message: string; details: string[] } | null> => null
	);
</script>

<!--
	Bits UI Dialog portals into `document.body` — the plays query
	`within(document.body)`. The dialog mounts open (open arg).
-->

<Story
	name="Validates the name grammar before Create"
	play={async (_ctx) => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText(m.rbac_new_template())).toBeVisible());

		// An invalid name shows the inline hint and keeps Create disabled.
		const nameInput = body.getByPlaceholderText('sales_rep');
		await userEvent.type(nameInput, 'Sales Rep!');
		await expect(body.getByText(m.rbac_new_template_name_error())).toBeVisible();
		await expect(
			body.getByRole('button', { name: m.rbac_create_template_button() })
		).toBeDisabled();

		// A valid name and label still hold Create back: the description
		// gates too, and both gated fields carry the marker.
		await userEvent.clear(nameInput);
		await userEvent.type(nameInput, 'field_auditor');
		await userEvent.type(
			body.getByLabelText(m.rbac_template_label(), { exact: false }),
			'Field auditor'
		);
		await expect(body.getAllByText(m.rbac_new_template_required())).toHaveLength(2);
		await expect(
			body.getByRole('button', { name: m.rbac_create_template_button() })
		).toBeDisabled();

		// The description completes the form and arms Create.
		await userEvent.type(
			body.getByLabelText(m.common_description(), { exact: false }),
			'Field audit rights'
		);
		const create = body.getByRole('button', { name: m.rbac_create_template_button() });
		await expect(create).toBeEnabled();

		// Confirm hands the trimmed payload to the host and closes.
		await userEvent.click(create);
		await expect(createSpy).toHaveBeenCalledWith(
			'field_auditor',
			'Field auditor',
			'Field audit rights',
			false
		);
		await waitFor(() => {
			expect(body.queryByText(m.rbac_new_template())).toBeNull();
		});
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewTemplateDialog open={args.open} oncreate={createSpy} />
		</div>
	{/snippet}
</Story>

<Story
	name="Roles-editor entry offers the follow option"
	args={{ open: true, allowFollow: true, fromRoleLabel: 'Field Sales' }}
	play={async (_ctx) => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText(m.rbac_new_template())).toBeVisible());

		// The follow option renders with the source role's label.
		const follow = body.getByRole('checkbox') as HTMLInputElement;
		await expect(follow.checked).toBe(false);

		await userEvent.type(body.getByPlaceholderText('sales_rep'), 'field_sales_tpl');
		await userEvent.type(
			body.getByLabelText(m.rbac_template_label(), { exact: false }),
			'Field sales template'
		);
		await userEvent.type(
			body.getByLabelText(m.common_description(), { exact: false }),
			'Field sales rights'
		);
		await userEvent.click(follow);
		await userEvent.click(body.getByRole('button', { name: m.rbac_create_template_button() }));

		// The follow choice rides back to the host: the role becomes composed.
		await expect(createSpy).toHaveBeenCalledWith(
			'field_sales_tpl',
			'Field sales template',
			'Field sales rights',
			true
		);
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewTemplateDialog
				open={args.open}
				allowFollow={args.allowFollow}
				fromRoleLabel={args.fromRoleLabel}
				oncreate={createSpy}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="Warns when the name is already in use"
	args={{ open: true, existingNames: ['field_auditor', 'sales_rep'] }}
	play={async (_ctx) => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText(m.rbac_new_template())).toBeVisible());

		// A name the host already knows warns inline under the field.
		const nameInput = body.getByPlaceholderText('sales_rep');
		await userEvent.type(nameInput, 'field_auditor');
		await expect(body.getByText(m.rbac_new_template_name_duplicate())).toBeVisible();

		// The grammar error wins: a pattern-invalid name cannot match a
		// known template.
		await userEvent.clear(nameInput);
		await userEvent.type(nameInput, 'Field_Auditor');
		await expect(body.getByText(m.rbac_new_template_name_error())).toBeVisible();
		await expect(body.queryByText(m.rbac_new_template_name_duplicate())).toBeNull();

		// A duplicate keeps Create armed: the host list can lag the
		// server, so the backend refusal stays the authority.
		await userEvent.clear(nameInput);
		await userEvent.type(nameInput, 'field_auditor');
		await userEvent.type(
			body.getByLabelText(m.rbac_template_label(), { exact: false }),
			'Field auditor'
		);
		await userEvent.type(
			body.getByLabelText(m.common_description(), { exact: false }),
			'Field audit rights'
		);
		await expect(body.getByRole('button', { name: m.rbac_create_template_button() })).toBeEnabled();

		// A fresh name clears the warning.
		await userEvent.clear(nameInput);
		await userEvent.type(nameInput, 'field_auditor_2');
		await expect(body.queryByText(m.rbac_new_template_name_duplicate())).toBeNull();
		await expect(body.getByText(m.rbac_new_template_name_helper())).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewTemplateDialog open={args.open} existingNames={args.existingNames} oncreate={createSpy} />
		</div>
	{/snippet}
</Story>
