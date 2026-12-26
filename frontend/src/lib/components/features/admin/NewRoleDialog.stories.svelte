<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import NewRoleDialog from './NewRoleDialog.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/NewRoleDialog',
		component: NewRoleDialog,
		tags: ['autodocs'],
		args: {
			open: true,
			oncreate: async (_name: string, _desc: string, _level: number) => null
		}
	});
</script>

<script lang="ts">
	import { tick } from 'svelte';
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import type { NewRoleTemplate } from './NewRoleDialog.svelte';

	// Shared mock that rejects with a validation-shaped error — used by the
	// "Duplicate name surfaces structured validation error" story to lock in
	// that the dialog renders the field-scoped detail line, not just the
	// bare "Document validation failed" headline.
	const duplicateReject = async () => ({
		message: 'Document validation failed',
		details: ["name — must be unique, but value 'test' already exists"]
	});

	// Mock that resolves successfully and records the payload — used by the
	// "Create submits the level in the callback payload" story to lock in that
	// the callback receives `level` as a number.
	const createResolve = fn(async (_name: string, _desc: string, _level: number) => null);

	// Shared open state for the reopen story: the dialog is controlled through a
	// real binding so the play can close it (a successful create) and open it
	// again — the path that used to leak the previous entry into the fresh form.
	let reopenOpen = $state(true);
	const reopenCreate = fn(async (_name: string, _desc: string, _level: number) => null);

	// Step-2 harness: synthetic templates (no RoleTemplate seed exists) and
	// one existing role for the copy start.
	const startCreate = fn(
		async (
			_name: string,
			_desc: string,
			_level: number,
			_start: unknown
		): Promise<string | { message: string; details: string[] } | null> => null
	);
	const startRoles = [{ name: 'editor', label: 'Editor' }];
	const startTemplates = [
		{
			name: 'sales_rep',
			label: 'Sales rep',
			description: 'Works own deals and reads every contact.',
			rightsCount: 4,
			content: {
				permissions: [
					{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
					{ action: 'create', on: 'crm.Deal', scope: ['$mine'] },
					{ action: 'update', on: 'crm.Deal', scope: ['$mine'] },
					{ action: 'read', on: 'crm.Contact' }
				]
			}
		}
	];

	// Open-refresh harness: the host callback appends a template created after
	// the page loaded, mirroring the reload an open refetch performs.
	let refreshOpen = $state(false);
	let refreshCalls = $state(0);
	let refreshTemplates = $state<NewRoleTemplate[]>([...startTemplates]);
	const onOpenRefresh = () => {
		refreshCalls += 1;
		if (!refreshTemplates.some((t) => t.name === 'fresh_template')) {
			refreshTemplates = [
				...refreshTemplates,
				{
					name: 'fresh_template',
					label: 'Fresh template',
					description: 'Created after the page loaded.',
					rightsCount: 1,
					content: { permissions: [{ action: 'read', on: 'crm.Deal' }] }
				}
			];
		}
	};
</script>

<!--
	Bits UI `Dialog.Portal` mounts content into `document.body`, so the `play`
	functions query `within(document.body)` rather than the canvas root. The dialog
	is opened via a `Dialog.Root` controlled by the `open` arg.
-->

<Story
	name="Default — open with visible Create button text"
	args={{ open: true }}
	play={async ({ canvasElement: _canvasElement }) => {
		await waitFor(() => {
			expect(within(document.body).getByRole('heading', { name: 'New role' })).toBeVisible();
		});

		// Regression guard for the "no text" bug: the Next button's accessible
		// name must be the visible label (step 2 shows "Create role"; step 1
		// shows "Next"). The accessible name derives from the rendered text
		// content, so an invisible label would surface as an empty name.
		const nextBtn = within(document.body).getByRole('button', { name: m.rbac_new_role_next() });
		await expect(nextBtn).toBeVisible();
		await expect(nextBtn).toBeDisabled();

		// The required level field must be present; empty, it keeps Create
		// disabled (the field is required, so an untouched dialog cannot submit).
		const levelInput = within(document.body).getByLabelText('Level');
		await expect(levelInput).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog open={args.open} oncreate={args.oncreate} />
		</div>
	{/snippet}
</Story>

<Story
	name="Invalid name shows inline hint, Create stays disabled"
	args={{ open: true }}
	play={async ({ canvasElement: _canvasElement }) => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		const input = body.getByPlaceholderText('e.g. content_editor');
		await userEvent.type(input, 'Bad Name With Spaces');
		await expect(
			body.getByText(/Must start with a letter; only lowercase letters, digits, and underscores/)
		).toBeVisible();
		// The Next button stays disabled until the name matches the pattern.
		const nextBtn = body.getByRole('button', { name: m.rbac_new_role_next() });
		await expect(nextBtn).toBeDisabled();
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog open={args.open} oncreate={args.oncreate} />
		</div>
	{/snippet}
</Story>

<Story
	name="Duplicate name surfaces structured validation error"
	args={{ open: true, oncreate: duplicateReject }}
	play={async ({ canvasElement: _canvasElement }) => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		const input = body.getByPlaceholderText('e.g. content_editor');
		await userEvent.type(input, 'test');
		await userEvent.type(body.getByLabelText('Level'), '50');
		await userEvent.click(body.getByRole('button', { name: m.rbac_new_role_next() }));
		await userEvent.click(body.getByRole('button', { name: m.admin_create_role_button() }));

		// The headline AND the field-scoped detail line must both be visible
		// (regression guard for the "unhelpful error: Document validation failed only").
		await waitFor(() => {
			expect(body.getByText('Document validation failed')).toBeVisible();
		});
		await expect(
			body.getByText("name — must be unique, but value 'test' already exists")
		).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog open={args.open} oncreate={args.oncreate} />
		</div>
	{/snippet}
</Story>

<Story
	name="Create submits the level in the callback payload"
	args={{ open: true, oncreate: createResolve }}
	play={async ({ canvasElement: _canvasElement, args }) => {
		createResolve.mockClear();
		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		await userEvent.type(body.getByPlaceholderText('e.g. content_editor'), 'test');
		await userEvent.type(body.getByLabelText('Level'), '50');
		await userEvent.click(body.getByRole('button', { name: m.rbac_new_role_next() }));
		await userEvent.click(body.getByRole('button', { name: m.admin_create_role_button() }));

		// The payload must carry `level` as a number, alongside the name and
		// the (optional, empty) description.
		await waitFor(() => {
			expect(args.oncreate).toHaveBeenCalledWith('test', '', 50, { mode: 'empty' });
		});
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog open={args.open} oncreate={args.oncreate} />
		</div>
	{/snippet}
</Story>

<Story
	name="Reopen after a successful create shows an empty form"
	play={async () => {
		reopenCreate.mockClear();
		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		await userEvent.type(body.getByPlaceholderText('e.g. content_editor'), 'clerk');
		await userEvent.type(body.getByLabelText('Level'), '50');
		await userEvent.type(body.getByLabelText(/Description/), 'Front desk clerk');
		await userEvent.click(body.getByRole('button', { name: m.rbac_new_role_next() }));
		await userEvent.click(body.getByRole('button', { name: m.admin_create_role_button() }));

		// A successful create closes the dialog.
		await waitFor(() => expect(reopenOpen).toBe(false));

		// Reopen: the form must be empty again.
		reopenOpen = true;
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());
		await expect(body.getByPlaceholderText('e.g. content_editor')).toHaveValue('');
		await expect(body.getByLabelText('Level')).toHaveValue('');
		await expect(body.getByLabelText(/Description/)).toHaveValue('');
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog bind:open={reopenOpen} oncreate={reopenCreate} />
		</div>
	{/snippet}
</Story>

<!-- Step 2 (§8.5): with templates offered, the composed start is the
			default, the chip pick shows the merged preview, and Create sends the
			template_refs payload — the server materializes the rights. -->
<Story
	name="Step 2 — start from templates with merged preview"
	args={{ open: true, templates: startTemplates, roles: startRoles, oncreate: startCreate }}
	play={async () => {
		startCreate.mockClear();
		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		// Step 1: name + level, then Next.
		await userEvent.type(body.getByPlaceholderText('e.g. content_editor'), 'field_sales');
		await userEvent.type(body.getByLabelText('Level'), '30');
		await userEvent.click(body.getByRole('button', { name: m.rbac_new_role_next() }));

		// Step 2: the templates start is pre-selected, so the chips render.
		await waitFor(() => expect(body.getByText(m.rbac_start_templates())).toBeVisible());
		await userEvent.click(body.getByRole('button', { name: /Sales rep/ }));

		// The merged preview: 4 rights across crm.Deal + crm.Contact.
		await expect(body.getByText(m.rbac_start_preview({ rights: 4, doctypes: 2 }))).toBeVisible();

		// Create sends the composed start — template_refs only.
		await userEvent.click(body.getByRole('button', { name: m.admin_create_role_button() }));
		await waitFor(() =>
			expect(startCreate).toHaveBeenCalledWith('field_sales', '', 30, {
				mode: 'templates',
				refs: ['sales_rep']
			})
		);
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog
				open={args.open}
				templates={args.templates}
				roles={args.roles}
				oncreate={startCreate}
			/>
		</div>
	{/snippet}
</Story>

<!-- Without templates the composed start is hidden entirely: Empty and
			Copy are the only options, and Create stays disabled until a copy
			source is picked. -->
<Story
	name="Step 2 — copy start without templates"
	args={{ open: true, templates: [], roles: startRoles, oncreate: startCreate }}
	play={async () => {
		startCreate.mockClear();
		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		await userEvent.type(body.getByPlaceholderText('e.g. content_editor'), 'junior_clerk');
		await userEvent.type(body.getByLabelText('Level'), '20');
		await userEvent.click(body.getByRole('button', { name: m.rbac_new_role_next() }));

		// No Templates radio; Empty is the default.
		await waitFor(() => expect(body.getByText(m.rbac_start_empty())).toBeVisible());
		expect(body.queryByText(m.rbac_start_templates())).toBeNull();

		// Copy needs a source before Create arms.
		await userEvent.click(body.getByText(m.rbac_start_copy()));
		await expect(body.getByRole('button', { name: m.admin_create_role_button() })).toBeDisabled();
		// The copy picker is the shared Select (a Bits UI combobox): focus opens
		// the option portal, and the row is picked from there.
		const copyPicker = body.getByPlaceholderText(m.rbac_start_copy_placeholder());
		await copyPicker.focus();
		await waitFor(() => expect(body.getByRole('option', { name: 'Editor' })).toBeVisible());
		await userEvent.click(body.getByRole('option', { name: 'Editor' }));
		await userEvent.click(body.getByRole('button', { name: m.admin_create_role_button() }));
		await waitFor(() =>
			expect(startCreate).toHaveBeenCalledWith('junior_clerk', '', 20, {
				mode: 'copy',
				sourceRole: 'editor'
			})
		);
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog
				open={args.open}
				templates={args.templates}
				roles={args.roles}
				oncreate={startCreate}
			/>
		</div>
	{/snippet}
</Story>

<!-- Opening the dialog refetches the template list: a template created after
		the page loaded must appear in step 2 without a reload. -->
<Story
	name="Open refetches the template list"
	play={async () => {
		refreshCalls = 0;
		refreshTemplates = [...startTemplates];
		// Retry-safe: force a fresh open so the effect fires again.
		refreshOpen = false;
		await tick();
		refreshOpen = true;

		const body = within(document.body);
		await waitFor(() => expect(body.getByPlaceholderText('e.g. content_editor')).toBeVisible());

		// Opening fires the host's refresh callback exactly once.
		await waitFor(() => expect(refreshCalls).toBe(1));

		// Step 2 lists the template created after the page loaded.
		await userEvent.type(body.getByPlaceholderText('e.g. content_editor'), 'late_role');
		await userEvent.type(body.getByLabelText('Level'), '10');
		await userEvent.click(body.getByRole('button', { name: m.rbac_new_role_next() }));
		await waitFor(() => expect(body.getByText('Fresh template')).toBeVisible());
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 400px;">
			<NewRoleDialog
				bind:open={refreshOpen}
				templates={refreshTemplates}
				roles={startRoles}
				onopen={onOpenRefresh}
				oncreate={startCreate}
			/>
		</div>
	{/snippet}
</Story>
