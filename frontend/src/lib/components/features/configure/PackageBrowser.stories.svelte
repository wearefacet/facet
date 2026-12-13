<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import PackageBrowser from './PackageBrowser.svelte';
	import { setPermissions } from '$lib/permissions.svelte';
	import type { CatalogEntry } from '$lib/packages/packagesClient.js';
	import type { InstalledRow } from '$lib/packages/installed.js';

	// The admin wildcard hydrates the permission store so the Upgrade and
	// Uninstall row buttons render — they are `can('core.Domain', …)`-gated.
	setPermissions({ '*.*': ['*'] });

	const ENTRY_HR: CatalogEntry = {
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
		installed_version: '0.9.0',
		installed_status: 'installed'
	};

	const ENTRY_LEAVE: CatalogEntry = {
		name: 'amplitude.leave',
		title: 'Leave & absence',
		summary: 'Leave requests, approval by line manager, balances per policy and a team calendar.',
		publisher: 'amplitude',
		readme_url: '',
		versions: ['0.4.1', '0.5.0'],
		releases: [{ version: '0.5.0', date: '2026-12-04', notes: 'Half-day requests.' }],
		tags: ['hr', 'time', 'app'],
		license: 'Apache-2.0',
		repository: '',
		verified: true,
		site: 'amplitude.solutions',
		content: { domains: 1, role_templates: 2, apps: 1 },
		installed_version: '0.4.1',
		installed_status: 'installed'
	};

	const ENTRY_CRM: CatalogEntry = {
		name: 'amplitude.crm-b2b',
		title: 'CRM B2B',
		summary: 'Accounts, contacts, deals and pipeline stages for account-based selling.',
		publisher: 'amplitude',
		readme_url: '',
		versions: ['1.0.0'],
		releases: [{ version: '1.0.0', date: '2026-12-04', notes: 'Stable release.' }],
		tags: ['crm', 'sales', 'app'],
		license: 'BSL-1.1',
		repository: '',
		verified: true,
		site: '',
		content: { domains: 1, role_templates: 3, apps: 2 },
		installed_version: null,
		installed_status: null
	};

	/** A community package: no verified marker, no content counts. */
	const ENTRY_SUPPLIERS: CatalogEntry = {
		name: 'northwind.suppliers',
		title: 'Contracts & suppliers',
		summary: 'Supplier records, contract files and renewal reminders before notice periods end.',
		publisher: 'Northwind Labs',
		readme_url: '',
		versions: ['0.2.0'],
		releases: [],
		tags: ['finance', 'legal', 'procurement'],
		license: 'MIT',
		repository: 'https://gitlab.com/northwind/facet-suppliers',
		verified: false,
		site: 'northwind.dev',
		content: null,
		installed_version: null,
		installed_status: null
	};

	/** No review marker at all — the index predates the verified field. */
	const ENTRY_FLEET: CatalogEntry = {
		name: 'openroad.fleet',
		title: 'Fleet & vehicles',
		summary: 'Vehicles, drivers, mileage logs and maintenance schedules.',
		publisher: 'openroad',
		readme_url: '',
		versions: ['0.1.2'],
		releases: [],
		tags: ['operations', 'assets'],
		license: 'MIT',
		repository: '',
		verified: null,
		site: '',
		content: null,
		installed_version: null,
		installed_status: null
	};

	const ENTRIES = [ENTRY_HR, ENTRY_LEAVE, ENTRY_CRM, ENTRY_SUPPLIERS, ENTRY_FLEET];

	const ROW_HR: InstalledRow = {
		name: 'amplitude.hr-core',
		version: '0.9.0',
		publisher: 'amplitude',
		status: 'installed',
		domainMap: { hr: 'hr' },
		surfaces: [{ kind: 'doctype', id: 'hr.Employee' }]
	};

	const ROW_EQUIPMENT: InstalledRow = {
		name: 'amplitude.equipment',
		version: '1.0.0',
		publisher: 'amplitude',
		status: 'partially_upgraded',
		domainMap: { equipment: 'equipment', assets: 'assets' },
		surfaces: []
	};

	// Installed one release behind the catalog — the Updates tab's row.
	const ROW_LEAVE: InstalledRow = {
		name: 'amplitude.leave',
		version: '0.4.1',
		publisher: 'amplitude',
		status: 'installed',
		domainMap: { leave: 'leave' },
		surfaces: []
	};

	// The teardown already ran: the record stays for its audit trail, one
	// release behind the catalog — it takes no row affordances anywhere.
	const ROW_FLEET: InstalledRow = {
		name: 'openroad.fleet',
		version: '0.1.0',
		publisher: 'openroad',
		status: 'uninstalled',
		domainMap: { fleet: 'fleet' },
		surfaces: []
	};

	// The loader sorts by name — the stories mirror that.
	const ROWS = [ROW_EQUIPMENT, ROW_FLEET, ROW_HR, ROW_LEAVE];

	const { Story } = defineMeta({
		title: 'Components/Features/Configure/PackageBrowser',
		component: PackageBrowser,
		tags: ['autodocs'],
		argTypes: {
			onopen: { table: { disable: true } },
			onupgrade: { table: { disable: true } },
			onuninstall: { table: { disable: true } }
		}
	});
</script>

<script lang="ts">
	import { expect, fn, userEvent, waitFor, within } from 'storybook/test';
</script>

<!--
	The browser is a pure view over the catalog entries and the installed
	rows: the plays drive the tabs, the search, the tag chips, and the row
	buttons, asserting the emitted callbacks. The host (the route page) owns
	the loads and the dialogs.
-->

<Story
	name="BrowseCardsRenderAndOpen"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		// The result line counts the whole catalog; the tab strip counts
		// browse / installed / updates.
		await expect(canvas.getByText('5 packages')).toBeVisible();
		await expect(canvas.getByRole('tab', { name: 'Browse 5' })).toBeVisible();
		await expect(canvas.getByRole('tab', { name: 'Installed 4' })).toBeVisible();
		await expect(canvas.getByRole('tab', { name: 'Updates 1' })).toBeVisible();

		// Cards carry the monogram, the verified pill, the publisher line,
		// the tag chips, and the meta + version footer.
		await expect(canvas.getByText('HR Core')).toBeVisible();
		await expect(canvas.getAllByText('Verified')).toHaveLength(3);
		await expect(canvas.getAllByText('by amplitude')).toHaveLength(3);
		// The card's tag chips — scoped to the card: '#people' also names a
		// chip in the tags row.
		const hrCard = within(canvas.getByRole('button', { name: 'HR Core' }));
		await expect(hrCard.getByText('#people')).toBeVisible();
		await expect(canvas.getByText('1 domain(s) · 4 role template(s) · 2 app(s)')).toBeVisible();
		await expect(canvas.getByText('v0.9.0 · Apache-2.0')).toBeVisible();

		// The up-to-date card shows the Installed pill; the older install
		// turns it into an Update pill. The pill is scoped to the card —
		// 'Installed' also names a tab.
		await expect(hrCard.getByText('Installed')).toBeVisible();
		await expect(canvas.getByText('Update 0.5.0')).toBeVisible();

		// Opening a card navigates: the callback carries the package name.
		await userEvent.click(canvas.getByRole('button', { name: 'HR Core' }));
		await expect(args.onopen).toHaveBeenCalledWith('amplitude.hr-core');
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={ENTRIES}
				catalogEnabled
				catalogFailed={false}
				catalogLoading={false}
				installed={ROWS}
				loadingInstalled={false}
				installedError={false}
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="SearchTagTokensAndChipsFilter"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// A #tag token prefix-matches the tags only.
		const search = canvas.getByRole('searchbox');
		await userEvent.type(search, '#hr');
		await waitFor(() => expect(canvas.getByText('2 of 5 packages')).toBeVisible());
		await expect(canvas.getByText('tagged #hr')).toBeVisible();
		await expect(canvas.getByRole('button', { name: 'HR Core' })).toBeVisible();
		await expect(canvas.getByRole('button', { name: 'Leave & absence' })).toBeVisible();
		await expect(canvas.queryByRole('button', { name: 'CRM B2B' })).toBeNull();

		// A plain token substring-matches the name/summary/publisher haystack.
		await userEvent.clear(search);
		await userEvent.type(search, 'pipeline');
		await waitFor(() => expect(canvas.getByText('1 of 5 packages')).toBeVisible());
		await expect(canvas.getByRole('button', { name: 'CRM B2B' })).toBeVisible();

		// Selected tags AND together with the query.
		await userEvent.click(canvas.getByRole('button', { name: '#crm 1' }));
		await userEvent.click(canvas.getByRole('button', { name: '#people 1' }));
		await waitFor(() => expect(canvas.getByText('No package matches')).toBeVisible());

		// Clear filters resets everything, chips included.
		await userEvent.click(canvas.getAllByRole('button', { name: 'Clear filters' })[0]);
		await waitFor(() => expect(canvas.getByText('5 packages')).toBeVisible());
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={ENTRIES}
				catalogEnabled
				catalogFailed={false}
				catalogLoading={false}
				installed={ROWS}
				loadingInstalled={false}
				installedError={false}
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="VerifiedOnlyToggle"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		// The toggle only renders when some entry is verified — here it is.
		const toggle = canvas.getByRole('button', { name: 'Verified only' });
		await expect(toggle).toHaveAttribute('aria-pressed', 'false');
		await userEvent.click(toggle);

		// Community and unmarked packages drop out; verified ones stay.
		await waitFor(() => expect(canvas.getByText('3 of 5 packages')).toBeVisible());
		await expect(toggle).toHaveAttribute('aria-pressed', 'true');
		await expect(canvas.getByRole('button', { name: 'HR Core' })).toBeVisible();
		await expect(canvas.queryByRole('button', { name: 'Contracts & suppliers' })).toBeNull();
		await expect(canvas.queryByRole('button', { name: 'Fleet & vehicles' })).toBeNull();

		await userEvent.click(toggle);
		await waitFor(() => expect(canvas.getByText('5 packages')).toBeVisible());
		await expect(args.onopen).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={ENTRIES}
				catalogEnabled
				catalogFailed={false}
				catalogLoading={false}
				installed={ROWS}
				loadingInstalled={false}
				installedError={false}
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="InstalledTabRowsEmitActions"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		await userEvent.click(canvas.getByRole('tab', { name: 'Installed 4' }));

		// One row per record: name + version, publisher + domain count, the
		// status badge; the update hint only when the catalog is newer.
		await waitFor(() => expect(canvas.getByText('amplitude.hr-core')).toBeVisible());
		await expect(canvas.getByText('v0.9.0')).toBeVisible();
		await expect(canvas.getByText('Partially upgraded')).toBeVisible();
		await expect(canvas.queryByText('Update 0.9.0')).toBeNull();

		// The row's main block opens the detail page.
		await userEvent.click(canvas.getByText('amplitude.hr-core'));
		await expect(args.onopen).toHaveBeenCalledWith('amplitude.hr-core');

		// Upgrade and Uninstall emit to the host — scoped to the HR row.
		const hrRow = within(canvas.getByText('amplitude.hr-core').closest('li') as HTMLElement);
		await userEvent.click(hrRow.getByRole('button', { name: 'Upgrade' }));
		await expect(args.onupgrade).toHaveBeenCalledWith('amplitude.hr-core');
		await userEvent.click(hrRow.getByRole('button', { name: 'Uninstall' }));
		await expect(args.onuninstall).toHaveBeenCalledWith(ROW_HR);

		// An uninstalled record stays listed with its badge but takes no
		// affordances — the teardown already ran; reinstall goes through the
		// browse card or the detail page.
		const fleetRow = within(canvas.getByText('openroad.fleet').closest('li') as HTMLElement);
		await expect(fleetRow.getByText('Uninstalled')).toBeVisible();
		await expect(fleetRow.queryByRole('button', { name: 'Upgrade' })).toBeNull();
		await expect(fleetRow.queryByRole('button', { name: 'Uninstall' })).toBeNull();
		await expect(fleetRow.queryByText('Update 0.1.2')).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={ENTRIES}
				catalogEnabled
				catalogFailed={false}
				catalogLoading={false}
				installed={ROWS}
				loadingInstalled={false}
				installedError={false}
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="UpdatesTabOffersNewerReleases"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);

		await userEvent.click(canvas.getByRole('tab', { name: 'Updates 1' }));

		// Only live rows the catalog prices a newer release for, each with
		// the installed → target move and a primary Update button. An
		// uninstalled record one release behind never qualifies.
		await waitFor(() => expect(canvas.getByText('amplitude.leave')).toBeVisible());
		await expect(canvas.getByText('0.4.1 → 0.5.0')).toBeVisible();
		await expect(canvas.queryByText('amplitude.hr-core')).toBeNull();
		await expect(canvas.queryByText('openroad.fleet')).toBeNull();

		await userEvent.click(canvas.getByRole('button', { name: 'Update 0.5.0' }));
		await expect(args.onupgrade).toHaveBeenCalledWith('amplitude.leave');
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={ENTRIES}
				catalogEnabled
				catalogFailed={false}
				catalogLoading={false}
				installed={ROWS}
				loadingInstalled={false}
				installedError={false}
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="DisabledCatalogKeepsInstalledRows"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// No registry configured: the note explains it, the installed rows
		// stay (upgrade/uninstall keep working), the tabs/search do not.
		await expect(
			canvas.getByText(
				'No marketplace registry is configured on this instance — upload a .facet-pkg archive to install a package.'
			)
		).toBeVisible();
		await expect(canvas.getByText('amplitude.hr-core')).toBeVisible();
		await expect(canvas.queryByRole('tab')).toBeNull();
		await expect(canvas.queryByRole('searchbox')).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={[]}
				catalogEnabled={false}
				catalogFailed={false}
				catalogLoading={false}
				installed={ROWS}
				loadingInstalled={false}
				installedError={false}
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="InstalledLoadFailureShowsNote"
	args={{
		onopen: fn(),
		onupgrade: fn(),
		onuninstall: fn()
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);

		// The error note lives on the installed list — switch tabs first.
		await userEvent.click(canvas.getByRole('tab', { name: 'Installed 0' }));
		await expect(canvas.getByText('The installed packages could not be loaded.')).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="width: 1100px; padding: 16px; background: var(--ground);">
			<PackageBrowser
				entries={ENTRIES}
				catalogEnabled
				catalogFailed={false}
				catalogLoading={false}
				installed={[]}
				loadingInstalled={false}
				installedError
				onopen={args.onopen}
				onupgrade={args.onupgrade}
				onuninstall={args.onuninstall}
			/>
		</div>
	{/snippet}
</Story>
