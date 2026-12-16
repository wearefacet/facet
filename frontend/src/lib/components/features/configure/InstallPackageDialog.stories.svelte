<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import InstallPackageDialog from './InstallPackageDialog.svelte';
	import type { FetchImpl } from '$lib/packages/packagesClient.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Configure/InstallPackageDialog',
		component: InstallPackageDialog,
		tags: ['autodocs'],
		argTypes: {
			// The stubbed fetch is a play-internal concern; the controls pane
			// stays focused on the observable surface (open + callback).
			fetchImpl: { table: { disable: true } },
			oninstalled: { table: { disable: true } }
		}
	});

	const PLAN = {
		manifest: { name: 'crm-b2b', version: '1.2.0', title: 'CRM for B2B', publisher: 'amplitude' },
		domains: [{ provided: 'crm', target: 'crm' }],
		doctypes: ['crm.Company', 'crm.Contact', 'crm.Deal'],
		role_templates: ['crm_sales'],
		offered_roles: ['sales'],
		apps: [] as { slug: string; rights: number | null }[],
		seed_documents: 3
	};

	const REPORT = {
		name: 'crm-b2b',
		version: '1.2.0',
		domains: [{ provided: 'crm', target: 'crm', created: true }],
		role_templates_created: 1,
		role_templates_updated: 0,
		role_templates_unchanged: 0,
		roles_created: 1,
		apps_created: 0,
		deployments_created: 0,
		seed_documents_created: 3,
		surfaces: 4
	};

	/**
	 * Builds a fetch stub: the plan route answers `plan` (its URL lands in
	 * `lastPlanUrl` for query assertions), the install route answers the
	 * `202` enqueue body, the status route always answers with `status`.
	 */
	function stubFetch(
		plan: Record<string, unknown> | { error: string },
		status: Record<string, unknown>
	): FetchImpl {
		return (async (input: string | URL | Request, _init?: RequestInit) => {
			const url = typeof input === 'string' ? input : input.toString();
			if (url.startsWith('/Api/core/Package/plan')) {
				lastPlanUrl = url;
				const ok = !('error' in plan);
				return new Response(JSON.stringify(plan), { status: ok ? 200 : 422 });
			}
			if (url.startsWith('/Api/core/Package/install/')) {
				return new Response(JSON.stringify(status), { status: 200 });
			}
			if (url === '/Api/core/Package/install' || url.startsWith('/Api/core/Package/install?')) {
				return new Response(
					JSON.stringify({ job_id: 'j1', package: 'crm-b2b', version: '1.2.0', status_url: '/s' }),
					{ status: 202 }
				);
			}
			return new Response(JSON.stringify({ error: 'unexpected route' }), { status: 404 });
		}) as FetchImpl;
	}

	// The plan URL the latest stubbed plan call received — plays assert on
	// it (query string) after resetting it. Stories run sequentially.
	let lastPlanUrl = '';
</script>

<script lang="ts">
	import { expect, within, userEvent, waitFor } from 'storybook/test';

	// Host-side open state for the reopen play — the two-way binding a real
	// host (the packages page) holds. The play flips it directly.
	let reopenOpen = $state(false);
</script>

<!--
	Bits UI `Dialog.Portal` mounts into `document.body`, so the play functions
	query `within(document.body)`. The file input is driven with
	`userEvent.upload` — a programmatic `value` set would not fire `change`.
	Every play closes the dialog at the end so later stories start with a
	clean portal. The reopen play drives a host-side `open` state (the same
	pattern PublishDialog's stories use) — that is exactly the host binding
	the reopen regression lives in.
-->

<Story
	name="ReopensAfterClose"
	play={async () => {
		const body = within(document.body);

		// Open through the host binding, close through the X (Dialog.Close —
		// the bits-ui internal close path, unlike the Cancel buttons)…
		reopenOpen = true;
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());
		await userEvent.click(body.getByTitle('Close'));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());

		// …and reopen through the host: the second open must remount the
		// dialog (the regression the user hit: after one close the button
		// did nothing, with no error).
		reopenOpen = true;
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());
		await expect(body.getByText('Check plan')).toBeDisabled();

		await userEvent.click(body.getByTitle('Close'));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());
		reopenOpen = false;
	}}
>
	{#snippet template()}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<InstallPackageDialog bind:open={reopenOpen} />
		</div>
	{/snippet}
</Story>

<Story
	name="InstallDisabledUntilAPackageIsPicked"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());

		const planBtn = body.getByRole('button', { name: 'Check plan' });
		await expect(planBtn).toBeDisabled();

		const pkg = new File(['PK\x03\x04'], 'crm-b2b-1.2.0.facet-pkg', { type: 'application/zip' });
		await userEvent.upload(document.querySelector('.file-input') as HTMLInputElement, pkg);
		await waitFor(() => expect(body.getByText('crm-b2b-1.2.0.facet-pkg')).toBeVisible());
		await expect(planBtn).toBeEnabled();

		// Clean up so later stories see a single dialog in the portal.
		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<InstallPackageDialog open={args.open} />
		</div>
	{/snippet}
</Story>

<Story
	name="ReviewRendersThePlanAndInstalls"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());

		const pkg = new File(['PK\x03\x04'], 'crm-b2b-1.2.0.facet-pkg', { type: 'application/zip' });
		await userEvent.upload(document.querySelector('.file-input') as HTMLInputElement, pkg);

		const planBtn = body.getByRole('button', { name: 'Check plan' });
		await waitFor(() => expect(planBtn).toBeEnabled());
		await userEvent.click(planBtn);

		// The review step: the manifest header, the domain row, the counts.
		await waitFor(() => expect(body.getByText('CRM for B2B 1.2.0')).toBeVisible());
		await expect(body.getByText('crm')).toBeVisible();
		await expect(body.getByText('Doctypes: 3')).toBeVisible();
		await expect(body.getByText('Suggested roles')).toBeVisible();

		// Tick the suggested role — the plan re-runs (the stub answers again).
		await userEvent.click(body.getByLabelText('sales'));
		await waitFor(() => expect(body.getByText('Re-checking the plan…')).toBeVisible());
		await waitFor(() => expect(body.queryByText('Re-checking the plan…')).toBeNull());

		const installBtn = body.getByRole('button', { name: 'Install package' });
		await waitFor(() => expect(installBtn).toBeEnabled());
		await userEvent.click(installBtn);

		// The stub answers 202 → succeeded immediately: the counters report.
		await waitFor(() => expect(body.getByText('crm-b2b 1.2.0')).toBeVisible());
		await expect(
			body.getByText('1 domain(s) · 1 role template(s) · 0 app(s) · 3 seed row(s)')
		).toBeVisible();

		await userEvent.click(body.getByRole('button', { name: 'Done' }));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<InstallPackageDialog
				open={args.open}
				fetchImpl={stubFetch(PLAN, {
					id: 'j1',
					status: 'succeeded',
					result: REPORT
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
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());

		const pkg = new File(['PK\x03\x04'], 'crm-b2b-1.2.0.facet-pkg', { type: 'application/zip' });
		await userEvent.upload(document.querySelector('.file-input') as HTMLInputElement, pkg);

		const planBtn = body.getByRole('button', { name: 'Check plan' });
		await waitFor(() => expect(planBtn).toBeEnabled());
		await userEvent.click(planBtn);

		// The backend's rejection surfaces verbatim (a 409 collision, the
		// version gate, an inconsistent package, …).
		await waitFor(() => expect(body.getByText('The plan failed.')).toBeVisible());
		await expect(body.getByText("Domain 'crm2' already exists")).toBeVisible();

		// Install another package returns to the pick step, dialog stays usable.
		await userEvent.click(body.getByRole('button', { name: 'Install another package' }));
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());

		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<InstallPackageDialog
				open={args.open}
				fetchImpl={stubFetch(
					{ error: "Domain 'crm2' already exists" },
					{
						id: 'j2',
						status: 'failed',
						error: 'unreachable',
						result: null
					}
				)}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="RegistrySourcePlansAndInstalls"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		// The source skips the pick step — the review renders straight away.
		await waitFor(() => expect(body.getByText('CRM for B2B 1.2.0')).toBeVisible());
		await expect(body.queryByText('Check plan')).toBeNull();
		await expect(body.getByText('Doctypes: 3')).toBeVisible();

		const installBtn = body.getByRole('button', { name: 'Install package' });
		await waitFor(() => expect(installBtn).toBeEnabled());
		await userEvent.click(installBtn);

		await waitFor(() => expect(body.getByText('crm-b2b 1.2.0')).toBeVisible());
		await expect(
			body.getByText('1 domain(s) · 1 role template(s) · 0 app(s) · 3 seed row(s)')
		).toBeVisible();

		// The success screen keeps the pick-another label — the retry label
		// belongs to the failure path.
		await expect(body.getByRole('button', { name: 'Install another package' })).toBeVisible();

		await userEvent.click(body.getByRole('button', { name: 'Done' }));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<InstallPackageDialog
				open={args.open}
				source={{ name: 'crm-b2b', version: '1.2.0' }}
				fetchImpl={stubFetch(PLAN, {
					id: 'j4',
					status: 'succeeded',
					result: REPORT
				})}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="RenamesReachThePlanQuery"
	args={{ open: true }}
	play={async () => {
		const body = within(document.body);
		await waitFor(() => expect(body.getByText('Install package')).toBeVisible());

		lastPlanUrl = '';

		const pkg = new File(['PK\x03\x04'], 'crm-b2b-1.2.0.facet-pkg', { type: 'application/zip' });
		await userEvent.upload(document.querySelector('.file-input') as HTMLInputElement, pkg);

		const planBtn = body.getByRole('button', { name: 'Check plan' });
		await waitFor(() => expect(planBtn).toBeEnabled());
		await userEvent.click(planBtn);
		await waitFor(() => expect(body.getByText('CRM for B2B 1.2.0')).toBeVisible());

		// An edited rename lands in the re-plan query string.
		await userEvent.type(body.getByLabelText('Installs as'), '2');
		await waitFor(() => expect(lastPlanUrl).toContain('into=crm%3Dcrm2'));
		// The debounced re-plan resolves back to the review before moving on —
		// a click mid-replan would race the DOM swap and detach the button.
		await waitFor(() => expect(body.queryByText('Re-checking the plan…')).toBeNull());

		// The review's Cancel returns to the pick step (only the X and the
		// pick step's Cancel close the dialog).
		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.getByRole('button', { name: 'Check plan' })).toBeDisabled());

		// …and the pick step's Cancel closes it.
		await userEvent.click(body.getByRole('button', { name: 'Cancel' }));
		await waitFor(() => expect(body.queryByText('Install package')).toBeNull());
	}}
>
	{#snippet template(args)}
		<div style="position: relative; width: 100%; min-height: 560px;">
			<InstallPackageDialog
				open={args.open}
				fetchImpl={stubFetch(PLAN, { id: 'j3', status: 'pending' })}
			/>
		</div>
	{/snippet}
</Story>
