<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import PackageDetailView from './PackageDetailView.svelte';
	import { setPermissions } from '$lib/permissions.svelte';
	import type { CatalogEntry } from '$lib/packages/packagesClient.js';
	import type { FetchImpl } from '$lib/packages/packagesClient.js';

	// The admin wildcard hydrates the permission store: the version card's
	// action is `can('core.Domain', 'create')`-gated and the plan dry run is
	// `can('iam.RoleTemplate', 'create')`-gated. The no-grant case is
	// covered by a story that narrows the manifest inside its play.
	setPermissions({ '*.*': ['*'] });

	const ENTRY: CatalogEntry = {
		name: 'amplitude.hr-core',
		title: 'HR Core',
		summary: 'Employees, positions, departments and contracts, with self-service for staff.',
		publisher: 'amplitude',
		readme_url: 'https://registry.example/hr-core/readme',
		versions: ['0.8.0', '0.9.0'],
		releases: [
			{
				version: '0.9.0',
				date: '2026-12-02',
				notes: 'Contract reminders and probation reminders.'
			},
			{ version: '0.8.0', date: '2026-11-14', notes: 'Fixes department hierarchy on CSV import.' }
		],
		tags: ['hr', 'people', 'app'],
		license: 'Apache-2.0',
		repository: 'https://github.com/wearefacet/pkg-hr-core',
		verified: true,
		site: 'amplitude.solutions',
		content: { domains: 1, role_templates: 4, apps: 2 },
		installed_version: null,
		installed_status: null
	};

	const ENTRY_INSTALLED: CatalogEntry = {
		...ENTRY,
		installed_version: '0.8.0',
		installed_status: 'installed'
	};

	/** Installed on the latest release — selecting an older one is the
	 *  forward-only note. */
	const ENTRY_LATEST: CatalogEntry = {
		...ENTRY,
		installed_version: '0.9.0',
		installed_status: 'installed'
	};

	const README = [
		'# HR Core',
		'',
		'One governed home for employee records — positions, departments, contracts.',
		'',
		'## Getting started',
		'',
		'- Give your HR lead the HR admin template',
		'- Import employees from CSV',
		'',
		'```csv',
		'first_name,last_name,email',
		'```',
		''
	].join('\n');

	const PLAN = {
		manifest: {
			name: 'amplitude.hr-core',
			version: '0.9.0',
			title: 'HR Core',
			publisher: 'amplitude'
		},
		domains: [{ provided: 'hr', target: 'hr' }],
		doctypes: ['hr.Employee', 'hr.Position', 'hr.Department', 'hr.Contract'],
		role_templates: ['hr_admin', 'hr_manager'],
		offered_roles: [],
		apps: [{ slug: 'My HR', rights: 4 }],
		seed_documents: 2,
		facet: '>= 0.2.6',
		facet_version: '0.2.7',
		requires_domains: ['directory']
	};

	/**
	 * Builds the detail fetch stub: the readme proxy route answers the raw
	 * markdown (or refuses), the plan route answers the dry-run plan (or
	 * refuses with the backend's message).
	 */
	function stubDetailFetch(
		readme: string | { error: string },
		plan: Record<string, unknown> | { error: string }
	): FetchImpl {
		return (async (input: string | URL | Request) => {
			const url = typeof input === 'string' ? input : input.toString();
			if (url.endsWith('/readme')) {
				if (typeof readme !== 'string')
					return new Response(JSON.stringify(readme), { status: 404 });
				return new Response(readme, {
					status: 200,
					headers: { 'Content-Type': 'text/markdown' }
				});
			}
			if (url.endsWith('/plan')) {
				const ok = !('error' in plan);
				return new Response(JSON.stringify(plan), { status: ok ? 200 : 422 });
			}
			return new Response(JSON.stringify({ error: 'unexpected route' }), { status: 404 });
		}) as FetchImpl;
	}

	const { Story } = defineMeta({
		title: 'Components/Features/Configure/PackageDetailView',
		component: PackageDetailView,
		tags: ['autodocs'],
		argTypes: {
			fetchImpl: { table: { disable: true } },
			onback: { table: { disable: true } },
			oninstall: { table: { disable: true } },
			onupdate: { table: { disable: true } },
			ontag: { table: { disable: true } },
			onmore: { table: { disable: true } }
		}
	});
</script>

<script lang="ts">
	import { expect, fn, userEvent, waitFor, within } from 'storybook/test';
</script>

<!--
	The detail view fetches the README and the plan through the injected
	fetch and emits the actions to the host. The version card's plays drive
	the selection: install (fresh), update (newer release), and the
	forward-only note (older selection).
-->

<Story
	name="HeaderReadmeAndInstall"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		// Header: title, verified pill, byline with the latest release date,
		// summary, and tag chips. The README carries its own h1, so the page
		// title assertion scopes to the first heading.
		await expect(canvas.getAllByRole('heading', { name: 'HR Core' }).length).toBeGreaterThan(0);
		await expect(canvas.getByText('Verified')).toBeVisible();
		await expect(canvas.getByText('by amplitude · updated 2026-12-02')).toBeVisible();
		await expect(canvas.getByText('#people')).toBeVisible();

		// README rendered from the proxy: the label arrives with the fetch,
		// the heading and the list items after the render.
		await waitFor(() => expect(canvas.getByText(/README\.md · v0\.9\.0/)).toBeVisible());
		await waitFor(() =>
			expect(canvas.getByRole('heading', { name: 'Getting started' })).toBeVisible()
		);
		await expect(canvas.getByText(/Give your HR lead/)).toBeVisible();

		// Version card: the latest release preselected, the date/notes rows.
		await expect(canvas.getByText('Not installed')).toBeVisible();
		await expect(canvas.getByText('Contract reminders and probation reminders.')).toBeVisible();

		// Install emits name + selected version.
		const install = canvas.getByRole('button', { name: 'Install 0.9.0' });
		await userEvent.click(install);
		await expect(args.oninstall).toHaveBeenCalledWith('amplitude.hr-core', '0.9.0');
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="UpdateAndInstalledStates"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		// The installed line and the per-row installed marker.
		await expect(canvas.getByText('Installed: 0.8.0')).toBeVisible();
		await expect(canvas.getByText('installed')).toBeVisible();

		// The default selection (latest) offers the update.
		const update = canvas.getByRole('button', { name: 'Update to 0.9.0' });
		await userEvent.click(update);
		await expect(args.onupdate).toHaveBeenCalledWith('amplitude.hr-core', '0.9.0');

		// Selecting the installed release disables the action.
		await userEvent.click(canvas.getByRole('button', { name: /0\.8\.0/ }));
		await waitFor(() => expect(canvas.getByRole('button', { name: 'Installed' })).toBeDisabled());
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY_INSTALLED}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="OlderSelectionShowsForwardOnlyNote"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		// Installed on the latest release: the default selection is a no-op.
		await waitFor(() => expect(canvas.getByRole('button', { name: 'Installed' })).toBeDisabled());

		// Selecting the older release hides the action behind the
		// forward-only note — no install/update button may appear.
		await userEvent.click(canvas.getByRole('button', { name: /0\.8\.0/ }));
		await waitFor(() =>
			expect(canvas.getByText(/0\.8\.0 is older than the installed 0\.9\.0/)).toBeVisible()
		);
		await expect(canvas.queryByRole('button', { name: 'Install 0.8.0' })).toBeNull();
		await expect(canvas.queryByRole('button', { name: 'Update to 0.8.0' })).toBeNull();
		await expect(args.oninstall).not.toHaveBeenCalled();
		await expect(args.onupdate).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY_LATEST}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="CapabilitiesAndRequirementsFromPlan"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// Capabilities — the dry-run plan: domains with their per-domain
		// doctype counts, templates, apps.
		await expect(canvas.getByText('Capabilities')).toBeVisible();
		await waitFor(() => expect(canvas.getByText('hr')).toBeVisible());
		await expect(canvas.getByText('4 doctype(s)')).toBeVisible();
		await expect(canvas.getByText('hr_admin')).toBeVisible();
		await expect(canvas.getByText('My HR')).toBeVisible();
		await expect(canvas.getByText('4 required rights')).toBeVisible();

		// Requirements — the facet range met by this build (the plan echoes
		// its version), and the required domains present on the instance.
		await expect(canvas.getByText('Requirements')).toBeVisible();
		await expect(canvas.getByText('>= 0.2.6')).toBeVisible();
		await expect(canvas.getByText('You run 0.2.7.')).toBeVisible();
		await expect(canvas.getByText('directory')).toBeVisible();
		await expect(
			canvas.getByText('Present on this instance — the install can proceed.')
		).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="NoTemplateGrantHidesPlanCards"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement, args }) => {
		// Without the template-create grant the plan cards never render —
		// the install affordance stays (it needs only the domain grant).
		setPermissions({ 'core.Domain': ['create', 'delete'] });
		const canvas = within(canvasElement);

		await expect(canvas.queryByText('Capabilities')).toBeNull();
		await expect(canvas.queryByText('Requirements')).toBeNull();
		await expect(canvas.getByRole('button', { name: 'Install 0.9.0' })).toBeVisible();

		// Restore the admin wildcard for the following stories.
		setPermissions({ '*.*': ['*'] });
		await expect(args.oninstall).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="AsideCardsAndEmittedNavigation"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		// License, repository (host-stripped label), and vendor cards.
		await expect(canvas.getByText('License')).toBeVisible();
		await expect(canvas.getByText('Apache-2.0')).toBeVisible();
		await expect(
			canvas.getByText(
				'Permissive. Use, modify and redistribute, keeping the notice and attribution.'
			)
		).toBeVisible();
		await expect(canvas.getByRole('link', { name: 'Read full LICENSE' })).toHaveAttribute(
			'href',
			'https://spdx.org/licenses/Apache-2.0.html'
		);
		await expect(canvas.getByText('Repository')).toBeVisible();
		await expect(canvas.getByText('github.com/wearefacet/pkg-hr-core')).toBeVisible();
		await expect(canvas.getByText('Vendor')).toBeVisible();
		await expect(canvas.getByText('3 package(s) · amplitude.solutions')).toBeVisible();

		// The tag chip browses the tag; More-from searches the publisher;
		// the back link returns to the browse tab.
		await userEvent.click(canvas.getByRole('button', { name: '#people' }));
		await expect(args.ontag).toHaveBeenCalledWith('people');
		await userEvent.click(canvas.getByRole('button', { name: 'More from amplitude' }));
		await expect(args.onmore).toHaveBeenCalledWith('amplitude');
		await userEvent.click(canvas.getByRole('button', { name: 'All packages' }));
		await expect(args.onback).toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReadmeFailureShowsNote"
	args={{
		fetchImpl: stubDetailFetch({ error: 'no readme' }, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('The README could not be loaded.')).toBeVisible());
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={ENTRY}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="NoReadmeSpansTheRow"
	args={{
		fetchImpl: stubDetailFetch(README, PLAN),
		publisherCount: 3,
		onback: fn(),
		oninstall: fn(),
		onupdate: fn(),
		ontag: fn(),
		onmore: fn()
	}}
	play={async ({ canvasElement }) => {
		// An index without a readme_url hides the article entirely — the
		// aside then spans the row (the cards flow as a grid) instead of
		// stranding in a narrow column beside empty space.
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('Capabilities')).toBeVisible());
		await expect(canvas.queryByText(/README\.md/)).toBeNull();
		await expect(canvas.getByText('Version')).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="width: 1180px; padding: 16px; background: var(--ground);">
			<PackageDetailView
				entry={{ ...ENTRY, readme_url: '' }}
				publisherCount={args.publisherCount}
				fetchImpl={args.fetchImpl}
				onback={args.onback}
				oninstall={args.oninstall}
				onupdate={args.onupdate}
				ontag={args.ontag}
				onmore={args.onmore}
			/>
		</div>
	{/snippet}
</Story>
