<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import AccountDetail from './AccountDetail.svelte';
	import { MockDataDriver } from '$lib/datasource/MockDriver.js';
	import { parseDoctypeDef } from '$lib/doctype/types.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { DocumentResponse } from '$lib/datasource/types.js';
	import type { AccountSession } from '../settings/SessionsSource.js';
	import type { ActivityEvent } from './accountActivity.js';
	import type { ApiKeyRecord, CreateApiKeyInput } from '$lib/iam/apiKeys.js';
	import type { CreatedAccountApiKey } from '$lib/iam/accountApiKeys.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/AccountDetail',
		component: AccountDetail,
		tags: ['autodocs']
	});

	const now = Date.now();
	const iso = (msAgo: number) => new Date(now - msAgo).toISOString();
	const HOUR = 3600_000;
	const DAY = 86400_000;

	const def = parseDoctypeDef({
		doctype: 'Account',
		domain: 'iam',
		fields: {
			email: { type: 'string', title: 'Email' },
			name: { type: 'string', title: 'Display Name' },
			// A contrast-safe green: the seeded `iam.Account` status color
			// (`#008f79`) fails the a11y contrast check on the tinted badge, so the
			// story uses a darker shade to keep the play function green.
			status: { type: 'enum', title: 'Status', values: [{ key: 'active', color: '#0b6b5c' }] },
			organizational_unit: { type: 'string', title: 'Organizational Unit' },
			service_account: { type: 'boolean', title: 'Service Account' },
			mfa_enabled: { type: 'boolean', title: 'MFA Enabled' },
			must_change_pw: { type: 'boolean', title: 'Must Change Password' },
			roles: { type: 'array', title: 'Roles', items: { type: 'reference', doctype: 'iam.Roles' } },
			default_role: { type: 'reference', doctype: 'iam.Roles', title: 'Default Role' },
			federated_identities: {
				type: 'array',
				title: 'Federated Identities',
				items: {
					type: 'object',
					properties: {
						provider: { type: 'string' },
						subject: { type: 'string' },
						linked_at: { type: 'datetime' }
					}
				}
			}
		}
	});

	const doc: DocumentResponse<Record<string, unknown>> = {
		data: {
			email: 'ada@example.tld',
			name: 'Ada Lovelace',
			status: 'active',
			organizational_unit: '/engineering/',
			service_account: false,
			mfa_enabled: true,
			must_change_pw: false,
			roles: ['iam.Roles.admin'],
			default_role: 'iam.Roles.admin',
			federated_identities: [{ provider: 'acme-sso', subject: 'sub-123', linked_at: iso(20 * DAY) }]
		},
		meta: {
			id: 'ada@example.tld',
			mid: 'm1',
			domain: 'iam',
			doc_type: 'Account',
			version: 3,
			schema_version: 1,
			display_name: 'Ada Lovelace',
			created_at: iso(30 * DAY),
			updated_at: iso(2 * HOUR)
		}
	};

	const sessions: AccountSession[] = [
		{
			session_id: '01JSESS0000000000000000D1',
			created_at: iso(30 * DAY),
			last_used: iso(2 * HOUR),
			user_agent:
				'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
			ip: '203.0.113.7',
			app: null,
			role: 'iam.Roles.admin'
		}
	];

	const events: ActivityEvent[] = [
		{ id: 'e1', event: 'login', details: 'MFA challenge passed', createdAt: iso(2 * HOUR) }
	];

	const serviceAccountDoc: DocumentResponse<Record<string, unknown>> = {
		data: {
			email: 'billing-sync@service.local',
			name: 'billing-sync',
			status: 'active',
			organizational_unit: '/engineering/',
			service_account: true,
			mfa_enabled: false,
			must_change_pw: false,
			roles: ['iam.Roles.editor'],
			default_role: 'iam.Roles.editor',
			federated_identities: []
		},
		meta: {
			id: '01JSVCACCOUNT0000000000000A',
			mid: 'm2',
			domain: 'iam',
			doc_type: 'Account',
			version: 1,
			schema_version: 1,
			display_name: 'billing-sync',
			created_at: iso(10 * DAY),
			updated_at: iso(2 * HOUR)
		}
	};

	const serviceAccountKeys: ApiKeyRecord[] = [
		{
			id: 'key-deploy',
			name: 'Deploy key',
			display_prefix: 'fct_de9pl0',
			role_id: 'iam.Roles.editor',
			created_at: iso(5 * DAY),
			expires_at: null,
			last_used_at: iso(3 * HOUR),
			revoked_at: null
		}
	];

	const driver = new MockDataDriver();
	void driver.domain('iam').doctype('Roles', [
		{ id: 'iam.Roles.admin', name: 'admin' },
		{ id: 'iam.Roles.viewer', name: 'viewer' },
		{ id: 'iam.Roles.editor', name: 'editor' }
	]);

	const sources = {
		listSessions: async (_accountId: string) => sessions,
		revokeSession: async (_accountId: string, _id: string) => {},
		revokeAllSessions: async (_accountId: string) => 0,
		listEvents: async (_driver: DataDriver, _accountId: string) => events,
		listAccountKeys: async (_accountId: string) => serviceAccountKeys,
		createAccountKey: async (
			_accountId: string,
			_input: CreateApiKeyInput
		): Promise<CreatedAccountApiKey> => {
			throw new Error('not expected in this story');
		},
		revokeAccountKey: async (_accountId: string, _keyId: string) => true
	};
</script>

<script lang="ts">
	import { expect, within, waitFor } from 'storybook/test';
</script>

<Story
	name="Full"
	args={{ ...sources }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('Ada Lovelace')).toBeVisible());
		// The four chapters render.
		await expect(canvas.getByRole('heading', { name: 'Identity' })).toBeVisible();
		await expect(canvas.getByRole('heading', { name: 'Credentials' })).toBeVisible();
		await expect(canvas.getByRole('heading', { name: 'Sessions' })).toBeVisible();
		await expect(canvas.getByRole('heading', { name: 'Activity' })).toBeVisible();
		// The session row and the activity row render.
		await waitFor(() => expect(canvas.getByText('203.0.113.7')).toBeVisible());
		await expect(canvas.getByText('Login')).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="background: var(--ground); min-height: 600px;">
			<AccountDetail
				{driver}
				{def}
				{doc}
				backHref="/Configure/access/accounts"
				listSessions={args.listSessions}
				revokeSession={args.revokeSession}
				revokeAllSessions={args.revokeAllSessions}
				listEvents={args.listEvents}
				listAccountKeys={args.listAccountKeys}
				createAccountKey={args.createAccountKey}
				revokeAccountKey={args.revokeAccountKey}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ServiceAccountShowsApiKeysPanel"
	args={{ ...sources }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() =>
			expect(canvas.getByRole('heading', { name: 'Account: billing-sync' })).toBeVisible()
		);
		await expect(canvas.getByRole('heading', { name: 'Credentials' })).toBeVisible();
		await expect(canvas.getByText('API keys for this machine identity.')).toBeVisible();
		await waitFor(() => expect(canvas.getByText('Deploy key')).toBeVisible());
		await expect(canvas.getByText('fct_de9pl0…')).toBeVisible();
		// Service accounts never get invite or password actions.
		await expect(canvas.queryByRole('button', { name: /Send invite|Resend invite/i })).toBeNull();
		await expect(
			canvas.queryByRole('button', { name: /Generate password|Regenerate password/i })
		).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="background: var(--ground); min-height: 600px;">
			<AccountDetail
				{driver}
				{def}
				doc={serviceAccountDoc}
				backHref="/Configure/access/accounts"
				listSessions={args.listSessions}
				revokeSession={args.revokeSession}
				revokeAllSessions={args.revokeAllSessions}
				listEvents={args.listEvents}
				listAccountKeys={args.listAccountKeys}
				createAccountKey={args.createAccountKey}
				revokeAccountKey={args.revokeAccountKey}
			/>
		</div>
	{/snippet}
</Story>
