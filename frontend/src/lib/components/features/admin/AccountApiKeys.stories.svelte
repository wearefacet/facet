<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import AccountApiKeys from './AccountApiKeys.svelte';
	import type { ApiKeyRecord, CreateApiKeyInput } from '$lib/iam/apiKeys.js';
	import type { CreatedAccountApiKey } from '$lib/iam/accountApiKeys.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/AccountApiKeys',
		component: AccountApiKeys,
		tags: ['autodocs']
	});

	// ── Fixtures ────────────────────────────────────────────────────────────
	const now = Date.now();
	const iso = (msAgo: number) => new Date(now - msAgo).toISOString();
	const DAY = 86400_000;
	const HOUR = 3600_000;

	const activeKey: ApiKeyRecord = {
		id: 'key-active',
		name: 'CI pipeline',
		display_prefix: 'fct_ci1ab2',
		role_id: 'iam.Roles.editor',
		created_at: iso(3 * DAY),
		expires_at: null,
		last_used_at: iso(2 * HOUR),
		revoked_at: null
	};

	const expiredKey: ApiKeyRecord = {
		id: 'key-expired',
		name: 'Reporting job',
		display_prefix: 'fct_re3cd4',
		role_id: 'iam.Roles.viewer',
		created_at: iso(40 * DAY),
		expires_at: iso(7 * DAY),
		last_used_at: iso(5 * DAY),
		revoked_at: null
	};

	const revokedKey: ApiKeyRecord = {
		id: 'key-revoked',
		name: 'Old deploy key',
		display_prefix: 'fct_ol5ef6',
		role_id: 'iam.Roles.production_editor',
		created_at: iso(90 * DAY),
		expires_at: null,
		last_used_at: iso(60 * DAY),
		revoked_at: iso(20 * DAY)
	};

	const ACCOUNT_ROLES = ['iam.Roles.viewer', 'iam.Roles.editor'];
	const DEFAULT_ROLE = 'iam.Roles.editor';
	const RAW_KEY = 'fct_zz9y8x7w6v5u4t3s2r1q0ponmlk';

	// Mutable fixtures for the create / revoke flows.
	let created = false;
	let newRow: ApiKeyRecord = activeKey;

	let lastCreateInput: CreateApiKeyInput | null = null;
	let lastRevokeArgs: { accountId: string; keyId: string } | null = null;
	let listCalls = 0;
	let changedCalls = 0;

	/** Mock API surface. `rows()` supplies the list result on every call. */
	function mocks(
		rows: () => ApiKeyRecord[],
		createImpl?: (accountId: string, input: CreateApiKeyInput) => Promise<CreatedAccountApiKey>,
		revokeImpl?: (accountId: string, keyId: string) => Promise<boolean>
	) {
		return {
			listKeys: async (_accountId: string) => rows(),
			createKey:
				createImpl ??
				(async (_accountId: string, _input: CreateApiKeyInput) => {
					throw new Error('not expected in this story');
				}),
			revokeKey:
				revokeImpl ??
				(async (_accountId: string, _keyId: string) => {
					throw new Error('not expected in this story');
				})
		};
	}
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor } from 'storybook/test';
	import CanFixture from './CanFixture.svelte';
	import ConfirmDialog from '$lib/components/primitives/surfaces/ConfirmDialog.svelte';

	const provisionManifest = { 'iam.Account': ['read', 'provision_credentials'] };
	const readOnlyManifest = { 'iam.Account': ['read'] };

	function bumpChanged() {
		changedCalls += 1;
	}
</script>

<!--
	The API surface is injected (`listKeys` / `createKey` / `revokeKey` props),
	so every story runs against mocks — no backend and no `apiFetch` involved.
	The permission manifest is injected through `CanFixture`: the create and
	revoke controls are gated on `provision_credentials`. Dialogs portal into
	`document.body`, so the play functions query `within(document.body)`.
-->

<Story
	name="ListsKeysWithStatusBadges"
	args={{
		roles: ACCOUNT_ROLES,
		defaultRole: DEFAULT_ROLE,
		...mocks(() => [activeKey, expiredKey, revokedKey])
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('CI pipeline')).toBeVisible());

		await expect(canvas.getByText('fct_ci1ab2…')).toBeVisible();
		await expect(canvas.getByText('Editor')).toBeVisible();
		await expect(canvas.getByText('Viewer')).toBeVisible();
		await expect(canvas.getByText('Production Editor')).toBeVisible();
		await expect(canvas.getByText('Active')).toBeVisible();
		await expect(canvas.getByText('Expired')).toBeVisible();
		await expect(canvas.getByText('Revoked')).toBeVisible();
		await expect(canvas.getByRole('button', { name: 'Create API key' })).toBeVisible();
		await expect(canvas.getAllByRole('button', { name: 'Revoke' })).toHaveLength(2);
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 400px;">
			<CanFixture manifest={provisionManifest}>
				<AccountApiKeys
					accountId="acc_bot"
					roles={args.roles}
					defaultRole={args.defaultRole}
					listKeys={args.listKeys}
					createKey={args.createKey}
					revokeKey={args.revokeKey}
					onchanged={bumpChanged}
				/>
			</CanFixture>
		</div>
	{/snippet}
</Story>

<Story
	name="EmptyState"
	args={{
		roles: ACCOUNT_ROLES,
		defaultRole: DEFAULT_ROLE,
		...mocks(() => [])
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText(/No API keys yet/)).toBeVisible());
		await expect(canvas.getByRole('button', { name: 'Create API key' })).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 400px;">
			<CanFixture manifest={provisionManifest}>
				<AccountApiKeys
					accountId="acc_bot"
					roles={args.roles}
					defaultRole={args.defaultRole}
					listKeys={args.listKeys}
					createKey={args.createKey}
					revokeKey={args.revokeKey}
					onchanged={bumpChanged}
				/>
			</CanFixture>
		</div>
	{/snippet}
</Story>

<Story
	name="ReadOnlyWithoutProvisionPermission"
	args={{
		roles: ACCOUNT_ROLES,
		defaultRole: DEFAULT_ROLE,
		...mocks(() => [activeKey])
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('CI pipeline')).toBeVisible());
		// Read access shows the list; write controls stay hidden.
		await expect(canvas.queryByRole('button', { name: 'Create API key' })).toBeNull();
		await expect(canvas.queryByRole('button', { name: 'Revoke' })).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 400px;">
			<CanFixture manifest={readOnlyManifest}>
				<AccountApiKeys
					accountId="acc_bot"
					roles={args.roles}
					defaultRole={args.defaultRole}
					listKeys={args.listKeys}
					createKey={args.createKey}
					revokeKey={args.revokeKey}
					onchanged={bumpChanged}
				/>
			</CanFixture>
		</div>
	{/snippet}
</Story>

<Story
	name="CreateFlowRevealsKeyOnce"
	args={{
		roles: ACCOUNT_ROLES,
		defaultRole: DEFAULT_ROLE,
		...mocks(
			() => (created ? [newRow, activeKey] : [activeKey]),
			async (_accountId: string, input: CreateApiKeyInput) => {
				created = true;
				lastCreateInput = input;
				newRow = {
					id: 'key-new',
					name: input.name,
					display_prefix: 'fct_ne7gh8',
					role_id: input.role,
					created_at: new Date().toISOString(),
					expires_at: input.expires_at ?? null,
					last_used_at: null,
					revoked_at: null
				};
				return {
					id: 'key-new',
					key: RAW_KEY,
					display_prefix: 'fct_ne7gh8',
					expires_at: input.expires_at ?? null,
					role_id: input.role
				};
			}
		)
	}}
	play={async ({ canvasElement }) => {
		created = false;
		lastCreateInput = null;
		changedCalls = 0;
		const canvas = within(canvasElement);
		const body = within(document.body);
		await waitFor(() => expect(canvas.getByText('CI pipeline')).toBeVisible());

		// Open the create dialog. The role is preselected from `defaultRole`,
		// so the play never touches the portalled role picker.
		await userEvent.click(canvas.getByRole('button', { name: 'Create API key' }));
		await waitFor(() => expect(body.getByText('New API key')).toBeVisible());
		await userEvent.type(body.getByPlaceholderText('e.g. CI pipeline'), 'Import bot');
		const createButtons = body.getAllByRole('button', { name: 'Create key' });
		await userEvent.click(createButtons[createButtons.length - 1]);

		// The reveal dialog shows the raw key exactly once.
		await waitFor(() => expect(body.getByText('API key created')).toBeVisible());
		await expect(body.getByText(RAW_KEY)).toBeVisible();
		await expect(lastCreateInput).toMatchObject({
			name: 'Import bot',
			role: 'iam.Roles.editor'
		});
		await expect(changedCalls).toBe(1);

		await userEvent.click(body.getByRole('button', { name: 'Done' }));
		await waitFor(() => expect(body.queryByText('API key created')).toBeNull());
		await waitFor(() => expect(canvas.getByText('Import bot')).toBeVisible());
		await expect(canvas.getByText('fct_ne7gh8…')).toBeVisible();
		await expect(canvas.queryByText(RAW_KEY)).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 400px;">
			<CanFixture manifest={provisionManifest}>
				<AccountApiKeys
					accountId="acc_bot"
					roles={args.roles}
					defaultRole={args.defaultRole}
					listKeys={args.listKeys}
					createKey={args.createKey}
					revokeKey={args.revokeKey}
					onchanged={bumpChanged}
				/>
			</CanFixture>
		</div>
	{/snippet}
</Story>

<Story
	name="RevokeFlowGoesThroughConfirmDialog"
	args={{
		roles: ACCOUNT_ROLES,
		defaultRole: DEFAULT_ROLE,
		listKeys: async (_accountId: string) => {
			listCalls += 1;
			return [activeKey, revokedKey];
		},
		createKey: async (
			_accountId: string,
			_input: CreateApiKeyInput
		): Promise<CreatedAccountApiKey> => {
			throw new Error('not expected in this story');
		},
		revokeKey: async (accountId: string, keyId: string) => {
			lastRevokeArgs = { accountId, keyId };
			return true;
		}
	}}
	play={async ({ canvasElement }) => {
		lastRevokeArgs = null;
		listCalls = 0;
		changedCalls = 0;
		const canvas = within(canvasElement);
		const body = within(document.body);
		await waitFor(() => expect(canvas.getByText('CI pipeline')).toBeVisible());

		// A story that just closed a dialog leaves `pointer-events: none` on
		// <body> for a tick — wait for it to clear before clicking.
		const revokeBtn = canvas.getByRole('button', { name: 'Revoke' });
		await waitFor(async () => {
			expect(document.body.style.pointerEvents).not.toBe('none');
			await userEvent.click(revokeBtn);
		});
		await waitFor(() => expect(body.getByText('Revoke “CI pipeline”?')).toBeVisible());

		// Cancelling keeps the key active and fires nothing.
		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await expect(canvas.getByText('Active')).toBeVisible();
		await expect(lastRevokeArgs).toBeNull();
		await expect(listCalls).toBe(0);

		// Confirming calls revokeKey and refreshes the list.
		const revokeBtn2 = canvas.getByRole('button', { name: 'Revoke' });
		await waitFor(async () => {
			expect(document.body.style.pointerEvents).not.toBe('none');
			await userEvent.click(revokeBtn2);
		});
		await waitFor(() => expect(body.getByText('Revoke “CI pipeline”?')).toBeVisible());
		await userEvent.click(body.getByRole('button', { name: 'Revoke key' }));
		await waitFor(() => expect(listCalls).toBe(1));
		await expect(lastRevokeArgs).toEqual({ accountId: 'acc_bot', keyId: 'key-active' });
		await expect(changedCalls).toBe(1);
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 400px;">
			<CanFixture manifest={provisionManifest}>
				<AccountApiKeys
					accountId="acc_bot"
					roles={args.roles}
					defaultRole={args.defaultRole}
					listKeys={args.listKeys}
					createKey={args.createKey}
					revokeKey={args.revokeKey}
					onchanged={bumpChanged}
				/>
				<ConfirmDialog />
			</CanFixture>
		</div>
	{/snippet}
</Story>
