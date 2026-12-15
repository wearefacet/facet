<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import TemplateEditor from './TemplateEditor.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/TemplateEditor',
		component: TemplateEditor,
		tags: ['autodocs'],
		// A11y backlog (audit 22 — see .storybook/preview.ts): axe violations
		// on the matrix surface. Fix, then remove.
		parameters: { a11y: { test: 'todo' } }
	});
</script>

<script lang="ts">
	import { createMockDriver } from '$lib/datasource/mock-seed.js';
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import type { TemplateListItem } from './rbacModel.js';
	import type { VisibleTagsPatch } from '$lib/iam/roleTags.js';

	// A fresh driver per story mount — same rule as the RbacEditor stories.
	const driver = createMockDriver();

	// One synthetic template (no RoleTemplate seed exists). The role-ish
	// powers (level, connectivity, budget, members) must NOT render here.
	const salesRepTemplate: TemplateListItem = {
		data: {
			name: 'sales_rep',
			label: 'Sales rep',
			description: 'Works own deals and reads every contact.',
			permissions: [
				{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
				{ action: 'create', on: 'crm.Deal', scope: ['$mine'] },
				{ action: 'update', on: 'crm.Deal', scope: ['$mine'] },
				{ action: 'read', on: 'crm.Contact' }
			],
			visible_tags: {}
		},
		meta: { id: 'iam.RoleTemplate.sales_rep', mid: 'mid-sales-rep-v1' }
	} as unknown as TemplateListItem;

	type SavePayload = {
		label: string;
		description: string;
		permissions: unknown[];
		visible_tags: VisibleTagsPatch;
	};
	const saveSpy = fn(async (_name: string, _payload: SavePayload) => {});
	const deleteSpy = fn(async (_name: string) => {});
</script>

<!--
	The editor renders inline (no portal) — the plays query the canvas.
	The matrix needs a domain expansion before rows show, like RbacEditor.
-->

<Story
	name="Template mode — no role powers, description required"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// Host-owned fields show the template identity; the immutable name
		// sits beside the editable label.
		await expect(canvas.getByDisplayValue('Sales rep')).toBeVisible();
		await expect(canvas.getByText('sales_rep')).toBeVisible();
		// The description loads into the textarea (a value property, not a
		// text node).
		await expect(canvas.getByPlaceholderText(m.rbac_new_template_desc_placeholder())).toHaveValue(
			'Works own deals and reads every contact.'
		);

		// The matrix renders (template mode keeps the same grants surface),
		// and the role connectivity strip does not.
		await userEvent.click(canvas.getByRole('button', { name: m.admin_expand_all() }));
		await expect(canvas.getByText('Deal', { selector: '.node-name' })).toBeVisible();
		await expect(canvas.queryByText(m.rbac_connectivity_label())).toBeNull();

		// Clean state: Save and Discard rest until something changes.
		const save = canvas.getByRole('button', { name: m.common_save() });
		await expect(save).toBeDisabled();
	}}
>
	{#snippet template()}
		<div style="min-height: 80vh">
			<TemplateEditor
				registry={driver.doctypeDefinitions}
				template={salesRepTemplate}
				onsave={saveSpy}
				ondelete={deleteSpy}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="Save gates on the description and sends the content"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// Touch a right (grant Deal read unrestricted) — the editor is dirty.
		await userEvent.click(canvas.getByRole('button', { name: m.admin_expand_all() }));
		const dealName = await canvas.findByText('Deal', { selector: '.node-name' });
		const dealRow = within(dealName.closest('.node-row') as HTMLElement);
		const readLabel = dealRow.getByText('Read', { exact: true });
		const cell = readLabel.closest('.node-action') as HTMLElement;
		const trigger = cell.querySelector('.scope-select-trigger');
		if (!trigger) throw new Error('scope trigger not found');
		await userEvent.click(trigger);
		await userEvent.click(
			await within(document.body).findByRole('option', { name: m.audit_filter_all_option() })
		);

		// Clearing the required description blocks the save…
		const desc = canvas.getByPlaceholderText(m.rbac_new_template_desc_placeholder());
		await userEvent.clear(desc);
		await expect(canvas.getByRole('button', { name: m.common_save() })).toBeDisabled();

		// …restoring it arms Save, which sends label + description + rights.
		await userEvent.type(desc, 'Grants own-deal work.');
		const save = canvas.getByRole('button', { name: m.common_save() });
		await expect(save).toBeEnabled();
		await userEvent.click(save);
		await waitFor(() => expect(saveSpy).toHaveBeenCalledTimes(1));
		const call = saveSpy.mock.calls[0] as unknown as [string, SavePayload];
		expect(call[0]).toBe('sales_rep');
		expect(call[1].label).toBe('Sales rep');
		expect(call[1].description).toBe('Grants own-deal work.');
		expect(call[1].permissions).toContainEqual({ action: 'read', on: 'crm.Deal' });
	}}
>
	{#snippet template()}
		<div style="min-height: 80vh">
			<TemplateEditor
				registry={driver.doctypeDefinitions}
				template={salesRepTemplate}
				onsave={saveSpy}
				ondelete={deleteSpy}
			/>
		</div>
	{/snippet}
</Story>
