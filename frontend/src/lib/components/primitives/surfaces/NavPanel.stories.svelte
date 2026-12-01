<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, within, userEvent, waitFor } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import NavPanel from './NavPanel.svelte';

	const { Story } = defineMeta({
		title: 'Components/Primitives/Surfaces/NavPanel',
		component: NavPanel,
		tags: ['autodocs'],
		argTypes: {
			domains: { control: 'object' }
		},
		// A11y backlog (audit 22 — see .storybook/preview.ts): axe violations
		// on this surface (contrast / ARIA structure). Fix, then remove.
		parameters: { a11y: { test: 'todo' } }
	});
</script>

<script lang="ts">
	import NavPanelInner from './NavPanel.svelte';
	import type { NavDomain } from '$lib/navTypes';
	import { createMockDriver } from '$lib/datasource/mock-seed.js';
	import { buildNavModel } from '$lib/navModel';
	import { setPermissions } from '$lib/permissions.svelte';

	// A fresh driver per story mount — keeps stories isolated and avoids
	// importing the singleton from `.storybook/preview.ts` (which lives
	// outside `src/` and is brittle to reach via relative paths).
	const driver = createMockDriver();

	// The stories render `activeRole="Administrator"`; grant the admin wildcard
	// so the Configure button (gated on `can('core.DocType', 'update')`) is
	// visible and the visual mockup matches production for an admin user.
	// `CanFixture` is not used because the full NavPanel composes `SidebarShell`
	// (which reads the global role/permissions stores directly), so the store
	// must be hydrated at mount.
	setPermissions({ '*.*': ['*'] });

	let navModel = $state<NavDomain[]>([]);
	let loaded = $state(false);

	$effect(() => {
		(async () => {
			navModel = await buildNavModel(driver);
			loaded = true;
		})();
	});

	// Pinned stand-in: the first doctype of the first domain.
	const pinnedDoctype = $derived(navModel[0]?.doctypes[0]?.qualified);

	// Two-way-bound active domain selection — mirrors what a host app would own.
	let activeDomainId = $state('');

	// Sample model for the Mockup story. The story owns the mockup content —
	// the production component has no static branch. Story sample props stay
	// literal; component chrome comes from the message catalogue.
	const mockDomains: NavDomain[] = [
		{
			id: 'logistics',
			label: 'Logistics Ops',
			color: 'var(--dt-shipment)',
			doctypes: [
				{ qualified: 'logistics.Shipment', label: 'Shipment', color: 'var(--dt-shipment)' },
				{ qualified: 'logistics.Carrier', label: 'Carrier', color: 'var(--dt-shipment)' },
				{ qualified: 'logistics.Warehouse', label: 'Warehouse', color: 'var(--dt-shipment)' },
				{ qualified: 'logistics.Route', label: 'Route', color: 'var(--dt-shipment)' },
				{ qualified: 'logistics.Inventory', label: 'Inventory', color: 'var(--dt-shipment)' },
				{
					qualified: 'logistics.Order',
					label: 'Order',
					color: 'var(--dt-shipment)',
					children: [
						{
							qualified: 'logistics.OrderLine',
							label: 'OrderLine',
							color: 'var(--dt-shipment)'
						},
						{
							qualified: 'logistics.OrderNote',
							label: 'OrderNote',
							color: 'var(--dt-shipment)'
						}
					]
				}
			]
		}
	];

	// One domain whose doctype carries a multi-word label, distinct from its id.
	// Regression guard for SIDEBAR-01: the href must be built from the id.
	const labelDomain: NavDomain[] = [
		{
			id: 'shop',
			label: 'Shop',
			color: 'var(--dt-shipment)',
			doctypes: [{ qualified: 'shop.FieldLab', label: 'Field Lab', color: 'var(--dt-shipment)' }]
		}
	];

	// Two domains, so the domain selector can be exercised: each row must be a
	// real link so the browser offers "open in a new tab" and middle-click works.
	const twoDomains: NavDomain[] = [
		...mockDomains,
		{
			id: 'finance',
			label: 'Finance',
			color: 'var(--dt-shipment)',
			doctypes: [
				{ qualified: 'finance.Invoice', label: 'Invoice', color: 'var(--dt-shipment)' },
				{ qualified: 'finance.Payment', label: 'Payment', color: 'var(--dt-shipment)' }
			]
		}
	];
</script>

<Story
	name="Default"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		// Doctype marks render the configured Lucide icon (not the diamond).
		const canvas = within(canvasElement);
		const navBtns = await canvas.findAllByRole('link');
		await expect(navBtns.length).toBeGreaterThan(0);
		await expect(canvasElement.querySelector('.doctype-icon-glyph svg')).not.toBeNull();

		// Lazy count regression: each doctype badge starts at `—` and flips
		// to a number once `loadForDomain` resolves for the active domain.
		// We poll the `.ct` badge spans (excluding the static `admin` chip on
		// the Configure button) until at least one shows a digit. A stuck `—`
		// is exactly the bug introduced by the lazy-count refactor.
		const start = Date.now();
		let digits = 0;
		while (Date.now() - start < 2500) {
			const badges = canvasElement.querySelectorAll('.nav-btn .ct');
			digits = [...badges].filter((b) => /\d/.test((b.textContent ?? '').trim())).length;
			if (digits > 0) break;
			await new Promise((r) => setTimeout(r, 50));
		}
		await expect(digits).toBeGreaterThan(0);
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
				<NavPanelInner
					collapsed={args.collapsed}
					domains={navModel}
					{driver}
					bind:activeDomainId
					activeDoctype={pinnedDoctype}
					account={{ id: 'u1', display_name: 'Yacine A.' }}
					activeRole="Administrator"
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading domains…</p>
		{/if}
	{/snippet}
</Story>

<Story
	name="OpenRailSearchIsInline"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// With the rail open the search is an inline field that filters the
		// doctype list in place — it must not open a floating popover.
		const input = await canvas.findByRole('searchbox', {
			name: m.nav_search_doctype_aria()
		});
		await expect(input).toBeVisible();
		await expect(canvasElement.querySelector('.navsearch-inline')).not.toBeNull();

		// Typing filters the nav list without any popup appearing. A match keeps
		// the doctype visible; a non-matching query shows the inline empty notice.
		await userEvent.type(input, 'carrier');
		await expect(canvasElement.querySelector('.navsearch-pop')).toBeNull();
		await expect(canvasElement.querySelector('.navsearch-inline-empty')).toBeNull();

		await userEvent.clear(input);
		await userEvent.type(input, 'zzzz-no-match');
		await waitFor(() =>
			expect(canvasElement.querySelector('.navsearch-inline-empty')).not.toBeNull()
		);
		await expect(canvasElement.querySelector('.navsearch-pop')).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
			<NavPanelInner collapsed={args.collapsed} domains={twoDomains} />
		</div>
	{/snippet}
</Story>

<!-- The avatar+name is a DropdownMenu trigger. The portalled menu content is
     not asserted via `play` (portalled content is flaky across iframes per the
     frontend workflow); the trigger button and its accessible name are the
     stable contract. `findByRole` waits for the async nav-model load to settle
     before asserting. -->
<Story
	name="ProfileMenuTrigger"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The trigger is a button labelled with the user's display name. The nav
		// model hydrates asynchronously, so use the async query.
		const trigger = await canvas.findByRole('button', { name: /Yacine A/ });
		await expect(trigger).toBeVisible();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
				<NavPanelInner
					collapsed={args.collapsed}
					domains={navModel}
					{driver}
					bind:activeDomainId
					activeDoctype={pinnedDoctype}
					account={{ id: 'u1', display_name: 'Yacine A.' }}
					activeRole="Administrator"
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading domains…</p>
		{/if}
	{/snippet}
</Story>

<Story
	name="AccessSteward"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		// F04-01: a role that manages access but holds no schema write still
		// gets the Configure entry. The shell then filters the sections, so the
		// steward lands on Access rather than the domain list.
		setPermissions({
			'iam.Roles': ['create', 'update', 'delete', 'read'],
			'iam.Account': ['update', 'read'],
			'core.DocType': ['read'],
			'core.Domain': ['read']
		});
		const canvas = within(canvasElement);
		// The Configure row is a nav button whose title names the mode.
		const configure = await canvas.findByTitle('Configure');
		await expect(configure).not.toBeNull();
	}}
>
	{#snippet template(args)}
		{#if loaded}
			<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
				<NavPanelInner
					collapsed={args.collapsed}
					domains={navModel}
					{driver}
					bind:activeDomainId
					activeDoctype={pinnedDoctype}
					account={{ id: 'u1', display_name: 'Sam Steward' }}
					activeRole="Access steward"
				/>
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading domains…</p>
		{/if}
	{/snippet}
</Story>

<Story name="Collapsed" args={{ collapsed: true }}>
	{#snippet template(args)}
		{#if loaded}
			<div style="position:relative;width:64px;height:90vh;min-height:600px;overflow:hidden">
				<NavPanelInner collapsed={args.collapsed} domains={navModel} {driver} bind:activeDomainId />
			</div>
		{:else}
			<p style="padding:24px;color:var(--text-3);font-size:13px">Loading…</p>
		{/if}
	{/snippet}
</Story>

<!-- Static mockup — sample domain data, no driver. The story renders the
     mockup content; the production component does not carry it. -->
<Story name="Mockup" args={{ collapsed: false }}>
	{#snippet template(args)}
		<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
			<NavPanelInner collapsed={args.collapsed} domains={mockDomains} />
		</div>
	{/snippet}
</Story>

<!-- Composition children nest under their parent as an expandable tree.
     Subtrees start expanded; the caret collapses a branch. The play function
     walks one collapse/expand cycle on the Order subtree. -->
<Story
	name="DoctypeTree"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The child row renders under its parent without any interaction.
		const orderLine = await canvas.findByRole('link', { name: 'OrderLine' });
		await expect(orderLine).toBeVisible();

		// The parent's caret reports the expanded state.
		const caret = canvas.getByRole('button', { name: m.nav_tree_collapse() });
		await expect(caret).toHaveAttribute('aria-expanded', 'true');

		// Collapse: the child rows leave the tree, the caret flips.
		await userEvent.click(caret);
		await expect(canvas.queryByRole('link', { name: 'OrderLine' })).toBeNull();
		await expect(caret).toHaveAttribute('aria-expanded', 'false');

		// Re-expand: the subtree comes back.
		await userEvent.click(canvas.getByRole('button', { name: m.nav_tree_expand() }));
		await expect(canvas.getByRole('link', { name: 'OrderLine' })).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
			<NavPanelInner collapsed={args.collapsed} domains={mockDomains} />
		</div>
	{/snippet}
</Story>

<!-- SIDEBAR-01: the doctype href carries the doctype id, never the display
     label. A label with a space (`Field Lab`) is not a valid doctype id, so
     building the route from the label 404s. Each row's `href` is
     `/<domain>/<doctype-id>`, encoded. -->
<Story
	name="DoctypeHrefUsesId"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The label is multi-word; the route must still use the id (`FieldLab`).
		const link = await canvas.findByRole('link', { name: 'Field Lab' });
		await expect(link.getAttribute('href')).toBe('/shop/FieldLab');
	}}
>
	{#snippet template(args)}
		<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
			<NavPanelInner collapsed={args.collapsed} domains={labelDomain} />
		</div>
	{/snippet}
</Story>

<!-- QB-2026-11-30-08: each domain row is a real link, so the browser's
     context menu offers "open in a new tab" and middle-click works. The
     disclosure opens first; then each row's `href` is the domain route. -->
<Story
	name="DomainLinks"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The disclosure starts closed: its list is inert and not yet in the
		// accessibility tree. Opening it (a native <details> toggle) exposes the
		// domain links.
		await userEvent.click(await canvas.findByLabelText(m.nav_domain_select_aria()));
		const details = canvasElement.querySelector<HTMLDetailsElement>('details.domain-switch');
		await expect(details?.open).toBe(true);

		for (const [label, id] of [
			['Logistics Ops', 'logistics'],
			['Finance', 'finance']
		] as const) {
			// The count badge joins the link's accessible name, hence the regex.
			const link = await canvas.findByRole('link', { name: new RegExp(`^${label}\\b`) });
			await expect(link.tagName).toBe('A');
			await expect(link.getAttribute('href')).toBe(`/${id}`);
		}
	}}
>
	{#snippet template(args)}
		<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
			<NavPanelInner collapsed={args.collapsed} domains={twoDomains} />
		</div>
	{/snippet}
</Story>

<!-- The domain disclosure closes on an outside click and on a plain domain
     selection, so it never lingers over the next domain's doctype list. -->
<Story
	name="DomainDisclosureCloses"
	args={{ collapsed: false }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const details = canvasElement.querySelector<HTMLDetailsElement>('details.domain-switch');
		const summary = await canvas.findByLabelText(m.nav_domain_select_aria());

		// An outside click closes the open disclosure.
		await userEvent.click(summary);
		await expect(details?.open).toBe(true);
		await userEvent.click(document.body);
		await waitFor(() => expect(details?.open).toBe(false));

		// Picking a domain closes it too.
		await userEvent.click(summary);
		await expect(details?.open).toBe(true);
		await userEvent.click(await canvas.findByRole('link', { name: /^Finance\b/ }));
		await waitFor(() => expect(details?.open).toBe(false));
	}}
>
	{#snippet template(args)}
		<div style="position:relative;width:260px;height:90vh;min-height:600px;overflow:hidden">
			<NavPanelInner collapsed={args.collapsed} domains={twoDomains} />
		</div>
	{/snippet}
</Story>
