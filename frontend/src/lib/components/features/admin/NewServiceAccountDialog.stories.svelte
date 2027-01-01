<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import NewServiceAccountDialog from './NewServiceAccountDialog.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/NewServiceAccountDialog',
		component: NewServiceAccountDialog,
		tags: ['autodocs']
	});
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import type {
		CreateServiceAccountInput,
		CreatedServiceAccount
	} from '$lib/iam/accountApiKeys.js';

	const ROLE_IDS = ['iam.Roles.viewer', 'iam.Roles.editor'];

	const createMock = fn(
		async (input: CreateServiceAccountInput): Promise<CreatedServiceAccount> => ({
			id: 'iam.Account.01JSVCACCOUNT00000000000A',
			email: 'billing-sync@service.local',
			name: input.name,
			roles: input.roles,
			default_role: input.roles[0] ?? ''
		})
	);
	const createdMock = fn(async (_id: string) => {});
	const failingCreate = async (
		_input: CreateServiceAccountInput
	): Promise<CreatedServiceAccount> => {
		throw new Error('Email already exists');
	};
	const rolesLoader = fn(async () => ROLE_IDS);
</script>

<!--
	Bits UI `Dialog.Portal` mounts content into `document.body`, so the `play`
	functions query `within(document.body)`. Every play closes the dialog at the
	end so later stories start with a clean portal.
-->

<Story
	name="ListsRolesAndDisablesSubmit"
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('New service account')).toBeVisible());

		await expect(body.getByRole('checkbox', { name: 'Viewer' })).toBeVisible();
		await expect(body.getByRole('checkbox', { name: 'Editor' })).toBeVisible();
		await expect(body.getByRole('button', { name: 'Create service account' })).toBeDisabled();

		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('New service account')).toBeNull());
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 480px;">
			<NewServiceAccountDialog
				open={true}
				roles={ROLE_IDS}
				createAccount={createMock}
				oncreated={createdMock}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="SubmitRequiresNameAndAtLeastOneRole"
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('New service account')).toBeVisible());

		const submit = body.getByRole('button', { name: 'Create service account' });
		await expect(submit).toBeDisabled();

		// A name alone is not enough.
		await userEvent.type(body.getByPlaceholderText('e.g. billing-sync'), 'billing-sync');
		await expect(submit).toBeDisabled();

		// One role arms the submit button.
		await userEvent.click(body.getByRole('checkbox', { name: 'Editor' }));
		await expect(submit).toBeEnabled();

		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('New service account')).toBeNull());
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 480px;">
			<NewServiceAccountDialog
				open={true}
				roles={ROLE_IDS}
				createAccount={createMock}
				oncreated={createdMock}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="SuccessfulSubmitCallsApiAndCallback"
	play={async () => {
		createMock.mockClear();
		createdMock.mockClear();
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('New service account')).toBeVisible());

		await userEvent.type(body.getByPlaceholderText('e.g. billing-sync'), 'billing-sync');
		await userEvent.click(body.getByRole('checkbox', { name: 'Editor' }));
		await userEvent.click(body.getByRole('button', { name: 'Create service account' }));

		await waitFor(() => {
			expect(createMock).toHaveBeenCalledWith({
				name: 'billing-sync',
				roles: ['iam.Roles.editor']
			});
		});
		await waitFor(() => {
			expect(createdMock).toHaveBeenCalledWith('iam.Account.01JSVCACCOUNT00000000000A');
		});
		await waitFor(() => expect(body.queryByText('New service account')).toBeNull());
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 480px;">
			<NewServiceAccountDialog
				open={true}
				roles={ROLE_IDS}
				createAccount={createMock}
				oncreated={createdMock}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="BackendErrorSurfacesInline"
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('New service account')).toBeVisible());

		await userEvent.type(body.getByPlaceholderText('e.g. billing-sync'), 'taken-name');
		await userEvent.click(body.getByRole('checkbox', { name: 'Viewer' }));
		await userEvent.click(body.getByRole('button', { name: 'Create service account' }));

		await waitFor(() => expect(body.getByText('Email already exists')).toBeVisible());
		await expect(body.getByText('New service account')).toBeVisible();

		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('New service account')).toBeNull());
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 480px;">
			<NewServiceAccountDialog
				open={true}
				roles={ROLE_IDS}
				createAccount={failingCreate}
				oncreated={createdMock}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="LoadsRolesFromLoaderWhenNotInjected"
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('New service account')).toBeVisible());

		await waitFor(() => expect(body.getByRole('checkbox', { name: 'Editor' })).toBeVisible());
		await expect(rolesLoader).toHaveBeenCalled();

		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('New service account')).toBeNull());
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 480px;">
			<NewServiceAccountDialog
				open={true}
				loadRoles={rolesLoader}
				createAccount={createMock}
				oncreated={createdMock}
			/>
		</div>
	{/snippet}
</Story>
