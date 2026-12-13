<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import UpgradePackageDialog from './UpgradePackageDialog.svelte';
	import type { FetchImpl } from '$lib/packages/packagesClient.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Configure/UpgradePackageDialog',
		component: UpgradePackageDialog,
		tags: ['autodocs'],
		argTypes: {
			// The stubbed fetch is a play-internal concern; the controls pane
			// stays focused on the observable surface (open + callback).
			fetchImpl: { table: { disable: true } },
			onchanged: { table: { disable: true } }
		}
	});

	const UPGRADE_PLAN = {
		installed_version: '1.2.0',
		target_version: '2.0.0',
		domains: [{ provided: 'crm', target: 'crm' }],
		doctypes: ['crm.Company', 'crm.Contact', 'crm.Deal'],
		role_templates: ['crm_sales'],
		apps: [{ slug: 'deals', rights: 2 }],
		seed_documents: 5,
		drift: [
			{ kind: 'document_view', id: 'crm.Deal.pipeline', state: 'modified' },
			{ kind: 'collection_view', id: 'crm.Company.board', state: 'deleted' }
		],
		template_impact: [
			{
				template: 'crm_sales',
				roles: [
					{
						role: 'iam.Roles.sales',
						members: 4,
						lines_added: [{ action: 'update', on: 'crm.Deal' }],
						lines_removed: [],
						tags_added: [],
						tags_removed: [],
						widens: true
					}
				]
			}
		],
		removed_doctypes: ['crm.LegacyLead']
	};

	const UPGRADE_REPORT = {
		name: 'crm-b2b',
		version: '2.0.0',
		doctypes_created: 0,
		doctypes_updated: 3,
		doctypes_unchanged: 0,
		role_templates_created: 0,
		role_templates_updated: 1,
		role_templates_unchanged: 0,
		apps_updated: 1,
		deployments_created: 1,
		seed_documents_created: 2,
		domain_documents_updated: 0,
		skipped_surfaces: ['document_view crm.Deal.pipeline', 'collection_view crm.Company.board'],
		surfaces: 9,
		warnings: [
			"doctype 'crm.LegacyLead' is not part of package crm-b2b 2.0.0 and was left in place"
		],
		status: 'partially_upgraded'
	};

	/**
	 * Builds a fetch stub: the upgrade route answers `dryRun` on the
	 * dry-run call and the `202` enqueue body on the execute call, the
	 * status route always answers with `status`.
	 */
	function stubFetch(
		dryRun: Record<string, unknown> | { error: string },
		enqueuedStatus: number,
		status: Record<string, unknown>
	): FetchImpl {
		return (async (input: string | URL | Request, _init?: RequestInit) => {
			const url = typeof input === 'string' ? input : input.toString();
			if (url.startsWith('/Api/core/Package/crm-b2b/upgrade')) {
				if (url.includes('dry_run=true')) {
					const ok = !('error' in dryRun);
					return new Response(JSON.stringify(dryRun), { status: ok ? 200 : 422 });
				}
				return new Response(
					JSON.stringify({ job_id: 'u1', package: 'crm-b2b', version: '2.0.0', status_url: '/u1' }),
					{ status: enqueuedStatus }
				);
			}
			if (url.startsWith('/Api/core/Package/install/')) {
				return new Response(JSON.stringify(status), { status: 200 });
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
	query `within(document.body)`. The archive input keeps the `.file-input`
	class the install stories target first. Every play closes the dialog at
	the end so later stories start with a clean portal.
-->

<Story
	name="ReviewRendersDriftAndImpact"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Upgrade crm-b2b')).toBeVisible());

		const pkg = new File(['PK\x03\x04'], 'crm-b2b-2.0.0.facet-pkg', { type: 'application/zip' });
		await userEvent.upload(document.querySelector('.file-input') as HTMLInputElement, pkg);

		const planBtn = body.getByRole('button', { name: 'Check plan' });
		await waitFor(() => expect(planBtn).toBeEnabled());
		await userEvent.click(planBtn);

		// The review: the version move, the drift list with its states, the
		// template impact line, the dropped doctypes.
		await waitFor(() => expect(body.getByText('1.2.0 → 2.0.0')).toBeVisible());
		await expect(body.getByText('Customized surfaces')).toBeVisible();
		await expect(body.getByText('crm.Deal.pipeline')).toBeVisible();
		await expect(body.getByText('modified')).toBeVisible();
		await expect(body.getByText('deleted')).toBeVisible();
		await expect(body.getByText('Role template impact')).toBeVisible();
		await expect(body.getByText('crm_sales')).toBeVisible();
		await expect(body.getByText('widens')).toBeVisible();
		await expect(body.getByText('Doctypes the release drops (kept in place)')).toBeVisible();

		// Drift demands the partial confirmation before the execute enables.
		const upgradeBtn = body.getByRole('button', { name: 'Upgrade package' });
		await expect(upgradeBtn).toBeDisabled();
		await userEvent.click(body.getByLabelText('Partial upgrade — keep the customized surfaces'));
		await waitFor(() => expect(upgradeBtn).toBeEnabled());
		await userEvent.click(upgradeBtn);

		// The stub answers 202 → succeeded immediately: the partial report.
		await waitFor(() => expect(body.getByText('crm-b2b 2.0.0')).toBeVisible());
		await expect(
			body.getByText('Partially upgraded — the customized surfaces kept their content.')
		).toBeVisible();

		await userEvent.click(body.getByRole('button', { name: 'Done' }));
		await waitFor(() => expect(body.queryByText('Upgrade crm-b2b')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<UpgradePackageDialog
				open={args.open}
				packageName="crm-b2b"
				fetchImpl={stubFetch(UPGRADE_PLAN, 202, {
					id: 'u1',
					status: 'succeeded',
					result: UPGRADE_REPORT
				})}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="RefusalRendersTheBackendMessage"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Upgrade crm-b2b')).toBeVisible());

		const pkg = new File(['PK\x03\x04'], 'crm-b2b-2.0.0.facet-pkg', { type: 'application/zip' });
		await userEvent.upload(document.querySelector('.file-input') as HTMLInputElement, pkg);

		const planBtn = body.getByRole('button', { name: 'Check plan' });
		await waitFor(() => expect(planBtn).toBeEnabled());
		await userEvent.click(planBtn);

		// The dry-run refusal (the version gate, an unreadable archive, a
		// signature that does not verify) surfaces on the pick step; the file
		// stays chosen and the retry stays one click away.
		await waitFor(() => expect(body.getByText('already the installed version')).toBeVisible());
		await expect(body.getByRole('button', { name: 'Check plan' })).toBeEnabled();

		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('Upgrade crm-b2b')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<UpgradePackageDialog
				open={args.open}
				packageName="crm-b2b"
				fetchImpl={stubFetch({ error: 'already the installed version' }, 202, {
					id: 'u2',
					status: 'failed',
					error: 'unreachable',
					result: null
				})}
			/>
		</div>
	{/snippet}
</Story>
