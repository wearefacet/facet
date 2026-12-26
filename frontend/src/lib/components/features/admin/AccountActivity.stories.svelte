<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import AccountActivity from './AccountActivity.svelte';
	import { MockDataDriver } from '$lib/datasource/MockDriver.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { ActivityEvent } from './accountActivity.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/AccountActivity',
		component: AccountActivity,
		tags: ['autodocs']
	});

	// The reader is injected, so the driver is never consulted — a bare mock
	// satisfies the prop.
	const driver = new MockDataDriver();

	const now = Date.now();
	const iso = (msAgo: number) => new Date(now - msAgo).toISOString();
	const HOUR = 3600_000;
	const DAY = 86400_000;

	const events: ActivityEvent[] = [
		{
			id: 'e1',
			event: 'login',
			details: 'MFA challenge passed, role: iam.Roles.admin',
			createdAt: iso(2 * HOUR)
		},
		{ id: 'e2', event: 'password_change', details: null, createdAt: iso(3 * DAY) },
		{
			id: 'e3',
			event: 'lockout',
			details: 'MFA lockout: too many attempts',
			createdAt: iso(9 * DAY)
		},
		{
			id: 'e4',
			event: 'session_revoked',
			details: 'Session=01JSESS0000000000000000D2 by=operator',
			createdAt: iso(10 * DAY)
		}
	];

	function mocks(rows: () => ActivityEvent[]) {
		return {
			listEvents: async (_driver: DataDriver, _accountId: string) => rows()
		};
	}
</script>

<script lang="ts">
	import { expect, within, waitFor } from 'storybook/test';
</script>

<Story
	name="ListsEvents"
	args={{ ...mocks(() => events) }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('Login')).toBeVisible());
		await expect(canvas.getByText('Password change')).toBeVisible();
		await expect(canvas.getByText('Lockout')).toBeVisible();
		await expect(canvas.getByText('Session revoked')).toBeVisible();
		await expect(canvas.getByText('MFA challenge passed, role: iam.Roles.admin')).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 300px;">
			<AccountActivity {driver} accountId="acc_test" listEvents={args.listEvents} />
		</div>
	{/snippet}
</Story>

<Story
	name="EmptyState"
	args={{ ...mocks(() => []) }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText(/No activity recorded/)).toBeVisible());
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground); min-height: 300px;">
			<AccountActivity {driver} accountId="acc_test" listEvents={args.listEvents} />
		</div>
	{/snippet}
</Story>
