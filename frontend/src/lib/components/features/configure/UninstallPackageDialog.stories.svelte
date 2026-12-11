<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import UninstallPackageDialog from './UninstallPackageDialog.svelte';
	import type { FetchImpl } from '$lib/packages/packagesClient.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Configure/UninstallPackageDialog',
		component: UninstallPackageDialog,
		tags: ['autodocs'],
		argTypes: {
			// The stubbed fetch is a play-internal concern; the controls pane
			// stays focused on the observable surface (open + callback).
			fetchImpl: { table: { disable: true } },
			onchanged: { table: { disable: true } }
		}
	});

	/** The mapped `InstalledRow` the page passes in — camelCase keys; the
	 *  uninstall summary reads the domain map and the surfaces off it. */
	const RECORD = {
		name: 'crm-b2b',
		version: '1.2.0',
		publisher: 'amplitude',
		status: 'installed',
		domainMap: { crm: 'crm' },
		surfaces: [
			{ kind: 'doctype', id: 'crm.Company', fingerprint: 'a' },
			{ kind: 'role_template', id: 'iam.RoleTemplate.crm_sales', fingerprint: 'b' },
			{ kind: 'app', id: 'app.App.deals', fingerprint: 'c' }
		]
	};

	const UNINSTALL_REPORT = {
		name: 'crm-b2b',
		domains_dropped: 1,
		roles_detached: 2,
		role_templates_deleted: 1,
		apps_disabled: 1,
		warnings: []
	};

	function stubFetch(status: Record<string, unknown>, enqueueError?: string): FetchImpl {
		return (async (input: string | URL | Request, _init?: RequestInit) => {
			const url = typeof input === 'string' ? input : input.toString();
			if (url.startsWith('/Api/core/Package/install/')) {
				return new Response(JSON.stringify(status), { status: 200 });
			}
			if (url === '/Api/core/Package/crm-b2b/uninstall') {
				const body = enqueueError
					? { error: enqueueError }
					: { job_id: 'x1', package: 'crm-b2b', status_url: '/x1' };
				return new Response(JSON.stringify(body), { status: enqueueError ? 403 : 202 });
			}
			return new Response(JSON.stringify({ error: 'unexpected route' }), { status: 404 });
		}) as FetchImpl;
	}
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor } from 'storybook/test';
</script>

<!--
	Bits UI `Dialog.Portal` mounts into `document.body`, so the play functions
	query `within(document.body)`. Every play closes the dialog at the end so
	later stories start with a clean portal.
-->

<Story
	name="ConfirmGateThenTeardownReport"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Uninstall crm-b2b')).toBeVisible());

		// The record's own summary: the domain to drop, the template, the app.
		await expect(body.getByText('Domains to drop')).toBeVisible();
		await expect(body.getByText('crm')).toBeVisible();
		await expect(body.getByText('crm_sales')).toBeVisible();
		await expect(body.getByText('deals')).toBeVisible();

		// The execute gate: the export confirmation.
		const uninstallBtn = body.getByRole('button', { name: 'Uninstall package' });
		await expect(uninstallBtn).toBeDisabled();
		await userEvent.click(body.getByLabelText('I exported the data I need'));
		await waitFor(() => expect(uninstallBtn).toBeEnabled());
		await userEvent.click(uninstallBtn);

		// The stub answers 202 → succeeded immediately: the teardown counters.
		await waitFor(() => expect(body.getByText('crm-b2b')).toBeVisible());
		await expect(
			body.getByText('1 domain(s) dropped · 1 role template(s) deleted · 1 app(s) disabled')
		).toBeVisible();

		await userEvent.click(body.getByRole('button', { name: 'Done' }));
		await waitFor(() => expect(body.queryByText('Uninstall crm-b2b')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<UninstallPackageDialog
				open={args.open}
				packageName="crm-b2b"
				record={RECORD}
				fetchImpl={stubFetch({ id: 'x1', status: 'succeeded', result: UNINSTALL_REPORT })}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="RefusalRendersTheBackendMessage"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Uninstall crm-b2b')).toBeVisible());

		await userEvent.click(body.getByLabelText('I exported the data I need'));
		const uninstallBtn = body.getByRole('button', { name: 'Uninstall package' });
		await waitFor(() => expect(uninstallBtn).toBeEnabled());
		await userEvent.click(uninstallBtn);

		// The enqueue refusal (a denied gate — the route answers 403 before
		// any job row) surfaces on the confirm step; the checkbox resets.
		await waitFor(() => expect(body.getByText('delete on core.Domain is denied')).toBeVisible());

		// Cancel closes from a fresh confirm step.
		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('Uninstall crm-b2b')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<UninstallPackageDialog
				open={args.open}
				packageName="crm-b2b"
				record={RECORD}
				fetchImpl={stubFetch(
					{ id: 'x2', status: 'failed', error: 'delete on core.Domain is denied', result: null },
					'delete on core.Domain is denied'
				)}
			/>
		</div>
	{/snippet}
</Story>
