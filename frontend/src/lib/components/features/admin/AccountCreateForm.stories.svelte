<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import AccountCreateForm from './AccountCreateForm.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/AccountCreateForm',
		component: AccountCreateForm,
		tags: ['autodocs']
	});
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import type { PersonAccountInput } from './AccountCreateForm.svelte';
	import type {
		CreateServiceAccountInput,
		CreatedServiceAccount
	} from '$lib/iam/accountApiKeys.js';

	const ROLE_IDS = ['iam.Roles.viewer', 'iam.Roles.editor'];

	const createPersonMock = fn(
		async (_input: PersonAccountInput): Promise<string> => 'iam.Account.new-person'
	);
	const createServiceMock = fn(
		async (input: CreateServiceAccountInput): Promise<CreatedServiceAccount> => ({
			id: 'iam.Account.01JSVCACCOUNT00000000000A',
			email: `${input.id}@service-acct.facet`,
			name: input.name,
			roles: input.roles,
			default_role: input.roles[0] ?? '',
			organizational_unit: input.organizational_unit ?? '/'
		})
	);
	const createdMock = fn(async (_id: string) => {});
	const cancelMock = fn(async () => {});
	const rolesLoader = fn(async () => ROLE_IDS);

	const failingPerson = async (_input: PersonAccountInput): Promise<string> => {
		throw new Error('Email already exists');
	};
</script>

<Story
	name="PersonIsDefaultAndFieldsVisible"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByRole('radio', { name: 'Person' })).toBeChecked();
		await expect(canvas.getByRole('radio', { name: 'Service account' })).not.toBeChecked();
		await expect(canvas.getByLabelText('Email')).toBeVisible();
		await expect(canvas.getByLabelText('Display Name')).toBeVisible();
		await expect(canvas.getByLabelText('Organizational Unit')).toBeVisible();
		await expect(canvas.queryByLabelText('ID')).toBeNull();
		await expect(canvas.getByRole('button', { name: 'Create account' })).toBeDisabled();
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="SwitchToServiceAccountShowsIdRolesAndEmailHelper"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('radio', { name: 'Service account' }));

		await expect(canvas.getByRole('radio', { name: 'Service account' })).toBeChecked();
		await expect(canvas.getByPlaceholderText('test-service')).toBeVisible();
		await expect(canvas.getByLabelText('Display Name')).toBeVisible();
		await expect(canvas.getByLabelText('Organizational Unit')).toBeVisible();
		await expect(canvas.getByRole('checkbox', { name: 'Editor' })).toBeVisible();
		await expect(canvas.getByText(/The account email is generated as test-service@/)).toBeVisible();
		await expect(canvas.getByRole('button', { name: 'Create service account' })).toBeDisabled();
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="PersonSubmitCallsCreatePerson"
	play={async ({ canvasElement }) => {
		createPersonMock.mockClear();
		createdMock.mockClear();
		const canvas = within(canvasElement);

		await userEvent.type(canvas.getByLabelText('Email'), 'ada@example.com');
		await userEvent.type(canvas.getByLabelText('Display Name'), 'Ada Lovelace');
		await userEvent.type(canvas.getByLabelText('Organizational Unit'), '/engineering/');
		await userEvent.click(canvas.getByRole('button', { name: 'Create account' }));

		await waitFor(() => {
			expect(createPersonMock).toHaveBeenCalledWith({
				email: 'ada@example.com',
				name: 'Ada Lovelace',
				organizational_unit: '/engineering/'
			});
		});
		await waitFor(() => {
			expect(createdMock).toHaveBeenCalledWith('iam.Account.new-person');
		});
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="ServiceSubmitCallsCreateServiceAccount"
	play={async ({ canvasElement }) => {
		createServiceMock.mockClear();
		createdMock.mockClear();
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('radio', { name: 'Service account' }));

		await userEvent.type(canvas.getByLabelText('ID'), 'billing-sync');
		await userEvent.type(canvas.getByLabelText('Display Name'), 'Billing Sync');
		await userEvent.type(canvas.getByLabelText('Organizational Unit'), '/engineering/');
		await userEvent.click(canvas.getByRole('checkbox', { name: 'Editor' }));
		await userEvent.click(canvas.getByRole('button', { name: 'Create service account' }));

		await waitFor(() => {
			expect(createServiceMock).toHaveBeenCalledWith({
				id: 'billing-sync',
				name: 'Billing Sync',
				roles: ['iam.Roles.editor'],
				organizational_unit: '/engineering/'
			});
		});
		await waitFor(() => {
			expect(createdMock).toHaveBeenCalledWith('iam.Account.01JSVCACCOUNT00000000000A');
		});
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="ServiceSubmitOmitsBlankOrganizationalUnit"
	play={async ({ canvasElement }) => {
		createServiceMock.mockClear();
		createdMock.mockClear();
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('radio', { name: 'Service account' }));

		await userEvent.type(canvas.getByLabelText('ID'), 'root-runner');
		await userEvent.type(canvas.getByLabelText('Display Name'), 'Root Runner');
		await userEvent.click(canvas.getByRole('checkbox', { name: 'Editor' }));
		await userEvent.click(canvas.getByRole('button', { name: 'Create service account' }));

		await waitFor(() => {
			expect(createServiceMock).toHaveBeenCalledWith({
				id: 'root-runner',
				name: 'Root Runner',
				roles: ['iam.Roles.editor']
			});
		});
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="BackendErrorSurfacesInline"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await userEvent.type(canvas.getByLabelText('Email'), 'taken@example.com');
		await userEvent.type(canvas.getByLabelText('Display Name'), 'Taken');
		await userEvent.click(canvas.getByRole('button', { name: 'Create account' }));

		await waitFor(() => expect(canvas.getByText('Email already exists')).toBeVisible());
		await expect(canvas.getByLabelText('Email')).toBeVisible();
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={failingPerson}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="ServiceIdValidationSurfacesInline"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('radio', { name: 'Service account' }));
		const idInput = canvas.getByLabelText('ID');
		await userEvent.type(idInput, 'app-reserved');
		await userEvent.tab();

		await waitFor(() => expect(canvas.getByText(/IDs cannot start with 'app-'/)).toBeVisible());
		await expect(canvas.getByRole('button', { name: 'Create service account' })).toBeDisabled();
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="LoadsRolesFromLoaderWhenNotInjected"
	play={async ({ canvasElement }) => {
		rolesLoader.mockClear();
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('radio', { name: 'Service account' }));

		await waitFor(() => expect(canvas.getByRole('checkbox', { name: 'Editor' })).toBeVisible());
		await expect(rolesLoader).toHaveBeenCalled();
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			loadRoles={rolesLoader}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>

<Story
	name="CancelCallsOncancel"
	play={async ({ canvasElement }) => {
		cancelMock.mockClear();
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(cancelMock).toHaveBeenCalled());
	}}
>
	{#snippet template()}
		<AccountCreateForm
			createPerson={createPersonMock}
			createServiceAccount={createServiceMock}
			roles={ROLE_IDS}
			oncreated={createdMock}
			oncancel={cancelMock}
		/>
	{/snippet}
</Story>
