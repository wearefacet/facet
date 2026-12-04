<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, userEvent, waitFor, within } from 'storybook/test';
	import QuickViewHost from './QuickViewHost.svelte';
	import CanFixture from '$lib/components/features/admin/CanFixture.svelte';
	import { MockDataDriver } from '$lib/datasource/MockDriver.js';
	import { DataSourceError } from '$lib/datasource/types.js';
	import type { DoctypeDef } from '$lib/doctype/types.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * The default `waitFor` budget in Storybook's Vitest integration is 1 s.
	 * A hydrated reference capsule needs three asynchronous steps (the drawer's
	 * registry lookup, the document `show()`, then the capsule's own
	 * `display_name` fetch), and under a loaded runner that overruns 1 s — the
	 * story then failed intermittently with "Unable to find role=button". The
	 * budget is widened here rather than at the assertion, so every wait in the
	 * file gets the same headroom.
	 */
	const HYDRATION_TIMEOUT = 5_000;

	const { Story } = defineMeta({
		title: 'Components/Primitives/Surfaces/QuickViewHost',
		component: QuickViewHost,
		// A11y backlog (audit 22 — see .storybook/preview.ts): axe violations
		// on this surface (contrast / ARIA structure). Fix, then remove.
		parameters: { a11y: { test: 'todo' } }
	});

	const STUB_ROOT_DEF: DoctypeDef = {
		domain: 'crm',
		doctype: 'Company',
		fields: [],
		children: [],
		actions: []
	};

	// A driver with one tombstoned membership: the registry knows the doctype
	// so the drawer resolves the def, then `show()` fails with the backend's
	// `410` tombstone contract (label + timestamp, no content).
	const driver = new MockDataDriver();
	driver.registerDoctype('crm', 'CompanyMembership', {
		domain: 'crm',
		doctype: 'CompanyMembership',
		fields: {
			name: { key: 'name', type: 'string' },
			// Self-reference: the drawer's fallback body hydrates it into a
			// clickable capsule that pushes a second nav entry.
			manager: { key: 'manager', type: 'reference', doctype: 'crm.CompanyMembership' }
		}
	});

	const seedDeleted = async () => {
		const ds = driver.domain('crm').doctype('CompanyMembership');
		const created = await ds.create({ name: 'secondary at Bob Williams' });
		await ds.doc(created.meta.id).delete();
		return created.meta.id;
	};

	let deletedId: string | null = null;

	async function ensureSeed(): Promise<string> {
		deletedId ??= await seedDeleted();
		return deletedId;
	}

	/** A live (non-tombstoned) membership for the drawer to display. */
	let liveId: string | null = null;

	async function ensureLiveSeed(): Promise<string> {
		if (liveId === null) {
			const created = await driver
				.domain('crm')
				.doctype('CompanyMembership')
				.create({ name: 'primary at Acme Ltd' });
			liveId = created.meta.id;
		}
		return liveId;
	}

	/**
	 * A reference target whose doctype is absent from the registry (the
	 * RBAC-scoped `core.DocType` list omits it) and whose REST read answers
	 * `403` — the caller lacks the read grant. The peek must say "no access",
	 * not "not found in registry".
	 */
	let forbiddenId: string | null = null;

	async function ensureForbiddenSeed(): Promise<string> {
		if (forbiddenId === null) {
			const ds = driver.domain('pay').doctype('Payroll');
			const created = await ds.create({ name: 'March payroll' });
			forbiddenId = created.meta.id;
			const originalDoc = ds.doc.bind(ds);
			ds.doc = (id: string) =>
				new Proxy(originalDoc(id), {
					get(target, prop, receiver) {
						if (prop === 'show') {
							return () => Promise.reject(new DataSourceError(403, 'Forbidden'));
						}
						const value = Reflect.get(target, prop, receiver);
						return typeof value === 'function' ? value.bind(target) : value;
					}
				});
		}
		return forbiddenId;
	}

	/** Resolved goto() targets — the storybook `$app/navigation` mock turns
	 *  every goto into a `storybook:goto` window event. */
	function collectGotoEvents(): { urls: string[]; done: () => void } {
		const urls: string[] = [];
		const handler = (e: Event) => {
			const detail = (e as CustomEvent).detail as unknown[];
			urls.push(String(detail[0]));
		};
		window.addEventListener('storybook:goto', handler);
		return { urls, done: () => window.removeEventListener('storybook:goto', handler) };
	}

	/**
	 * Two live memberships linked by reference — `crm.CompanyMembership`
	 * references itself (`manager`), so opening one in the drawer and following
	 * the `manager` capsule pushes a second nav entry.
	 */
	let linkedIds: { first: string; second: string } | null = null;

	async function ensureLinkedSeed(): Promise<{ first: string; second: string }> {
		if (linkedIds === null) {
			const ds = driver.domain('crm').doctype('CompanyMembership');
			const second = await ds.create({ name: 'primary at Initech' });
			const first = await ds.create({
				name: 'secondary at Initech',
				manager: `crm.CompanyMembership.${second.meta.id}`
			});
			linkedIds = { first: first.meta.id, second: second.meta.id };
		}
		return linkedIds;
	}

	/**
	 * A membership whose projection carries explicit actor ids — the backend
	 * mirrors `mutations.actioner_id` onto `created_by` / `last_updated_by`.
	 * `CREATOR_ID` is a bare account ULID backed by a real `iam.Account` row in
	 * the shared mock store, so the drawer resolves it to that account's label.
	 * `EDITOR_ID` is a machine principal, which renders the localized system
	 * label (never a broken `iam.Account` capsule). The values are stamped
	 * directly on the mock record (the mock write path stamps `system`).
	 */
	const CREATOR_ID = '06H3DZPV08AJ863GG2NXYWSZ7W';
	const CREATOR_NAME = 'Ada Lovelace';
	const EDITOR_ID = 'system:replication';
	let actorId: string | null = null;

	async function ensureActorSeed(): Promise<string> {
		if (actorId === null) {
			// The account the `created_by` id names. Without this row the drawer
			// falls back to the raw id and the label resolution goes untested.
			driver.docs.set(CREATOR_ID, {
				id: CREATOR_ID,
				domain: 'iam',
				doc_type: 'Account',
				content: { name: CREATOR_NAME, email: 'ada@example.com', status: 'active' },
				version: 1,
				schema_version: 1,
				created_at: '2026-01-01T00:00:00Z',
				updated_at: '2026-01-01T00:00:00Z',
				mutations: [],
				deleted_at: null,
				display_name: CREATOR_NAME
			});
			const ds = driver.domain('crm').doctype('CompanyMembership');
			const created = await ds.create({ name: 'primary at Acme Ltd' });
			actorId = created.meta.id;
			// The mock's internal record map — reach the record to stamp the
			// actor fields the backend trigger would have written.
			const store = ds as unknown as { docs: Map<string, Record<string, unknown>> };
			const record = store.docs.get(actorId);
			if (record) {
				record.created_by = CREATOR_ID;
				record.last_updated_by = EDITOR_ID;
			}
		}
		return actorId;
	}
</script>

<!--
	The QuickViewHost wraps a host surface and hands it `openReference` /
	`openRootDoc`. This story covers the tombstone path: the requested document
	exists as a tombstone, so the drawer renders a deleted card with a Restore
	affordance instead of the raw error.
-->
<Story
	name="DeletedReferenceShowsRestoreCard"
	play={async () => {
		const id = await ensureSeed();
		const canvas = within(document.body);
		await userEvent.click(canvas.getByRole('button', { name: 'Open deleted document' }));
		// The deleted card: surviving label, tombstone badge, dated note.
		await waitFor(() => expect(canvas.getByText('secondary at Bob Williams')).toBeVisible());
		await expect(canvas.getByText('Deleted')).toBeVisible();
		await expect(canvas.getByText(/This document has been deleted/)).toBeVisible();
		// Restore runs the full loop: the mock clears the tombstone and the
		// drawer loads the live document.
		await userEvent.click(canvas.getByRole('button', { name: 'Restore' }));
		await waitFor(() => expect(canvas.getByText('v1')).toBeVisible());
		expect(id).toBeTruthy();
	}}
>
	{#snippet template()}
		<CanFixture manifest={{ 'crm.CompanyMembership': ['update'] }}>
			{#await ensureSeed() then id}
				<div style="min-height: 480px; padding: 16px;">
					<QuickViewHost {driver} rootDef={STUB_ROOT_DEF} rootParentDocId="crm.Company">
						{#snippet trigger(api)}
							<button
								type="button"
								onclick={() =>
									api.openReference({ domain: 'crm', doctype: 'CompanyMembership', id })}
							>
								Open deleted document
							</button>
						{/snippet}
					</QuickViewHost>
				</div>
			{/await}
		</CanFixture>
	{/snippet}
</Story>

<!--
	An unreadable reference: the doctype is absent from the RBAC-scoped
	registry, and the REST read answers `403`. The peek must name the access
	cause instead of claiming the doctype is unknown.
-->
<Story
	name="UnreadableReferenceShowsNoAccess"
	play={async () => {
		await ensureForbiddenSeed();
		const canvas = within(document.body);
		await userEvent.click(canvas.getByRole('button', { name: 'Open unreadable document' }));
		await waitFor(() => expect(canvas.getByText(m.errors_reference_no_access())).toBeVisible());
		await expect(canvas.queryByText(/not found in registry/)).toBeNull();
	}}
>
	{#snippet template()}
		{#await ensureForbiddenSeed() then id}
			<div style="min-height: 480px; padding: 16px;">
				<QuickViewHost {driver} rootDef={STUB_ROOT_DEF} rootParentDocId="crm.Company">
					{#snippet trigger(api)}
						<button
							type="button"
							onclick={() => api.openReference({ domain: 'pay', doctype: 'Payroll', id })}
						>
							Open unreadable document
						</button>
					{/snippet}
				</QuickViewHost>
			</div>
		{/await}
	{/snippet}
</Story>

<!--
	With the drawer open, Enter opens the displayed document's full show page
	(the same target as the header's external-link affordance). The trigger
	button is blurred first — a focused control owns Enter natively, and the
	shortcut must not steal it.
-->
<Story
	name="EnterWithDrawerOpenNavigatesToShowPage"
	play={async () => {
		const id = await ensureLiveSeed();
		const canvas = within(document.body);
		await userEvent.click(canvas.getByRole('button', { name: 'Open live document' }));
		await waitFor(() =>
			expect(canvas.getAllByText('primary at Acme Ltd').length).toBeGreaterThan(0)
		);
		// Move focus off the trigger button — a focused button would keep its
		// native Enter click (the button re-opens the drawer instead).
		(document.activeElement as HTMLElement | null)?.blur();
		const gotoEvents = collectGotoEvents();
		try {
			await userEvent.keyboard('{Enter}');
			await waitFor(() => {
				expect(gotoEvents.urls.some((u) => u.includes(`/crm/CompanyMembership/${id}`))).toBe(true);
			});
		} finally {
			gotoEvents.done();
		}
	}}
>
	{#snippet template()}
		<CanFixture manifest={{ 'crm.CompanyMembership': ['update'] }}>
			{#await ensureLiveSeed() then id}
				<div style="min-height: 480px; padding: 16px;">
					<QuickViewHost {driver} rootDef={STUB_ROOT_DEF} rootParentDocId="crm.Company">
						{#snippet trigger(api)}
							<button
								type="button"
								onclick={() =>
									api.openReference({ domain: 'crm', doctype: 'CompanyMembership', id })}
							>
								Open live document
							</button>
						{/snippet}
					</QuickViewHost>
				</div>
			{/await}
		</CanFixture>
	{/snippet}
</Story>

<!--
	Escape closes the peek drawer from anywhere on the page — including from
	the row the table still highlights after opening it (the table's own
	Escape would otherwise only clear that highlight).
-->
<Story
	name="EscapeClosesDrawer"
	play={async () => {
		await ensureLiveSeed();
		const canvas = within(document.body);
		await userEvent.click(canvas.getByRole('button', { name: 'Open live document' }));
		await waitFor(() =>
			expect(canvas.getByRole('link', { name: m.doc_peek_open_aria() })).toBeVisible()
		);
		await userEvent.keyboard('{Escape}');
		// The drawer slides out, then drops its content.
		await waitFor(() =>
			expect(canvas.queryByRole('link', { name: m.doc_peek_open_aria() })).toBeNull()
		);
	}}
>
	{#snippet template()}
		<CanFixture manifest={{ 'crm.CompanyMembership': ['update'] }}>
			{#await ensureLiveSeed() then id}
				<div style="min-height: 480px; padding: 16px;">
					<QuickViewHost {driver} rootDef={STUB_ROOT_DEF} rootParentDocId="crm.Company">
						{#snippet trigger(api)}
							<button
								type="button"
								onclick={() =>
									api.openReference({ domain: 'crm', doctype: 'CompanyMembership', id })}
							>
								Open live document
							</button>
						{/snippet}
					</QuickViewHost>
				</div>
			{/await}
		</CanFixture>
	{/snippet}
</Story>

<!--
	Escape walks the nav stack back: after following a reference, the first
	Escape returns to the previous document (header Back still shown), the
	second closes the drawer.
-->
<Story
	name="EscapePopsBackThenCloses"
	play={async () => {
		await ensureLinkedSeed();
		const canvas = within(document.body);
		// The identity title names the document the drawer displays.
		const title = (name: string) => canvas.getByRole('heading', { name, level: 2 });
		await userEvent.click(canvas.getByRole('button', { name: 'Open linked document' }));
		await waitFor(() => expect(title('secondary at Initech')).toBeVisible());
		// Follow the `manager` reference onto the second document. Wait on the
		// capsule's *content*, not its role: the capsule renders as a button
		// immediately, with the raw id as a provisional label until the fetch
		// resolves. Asserting the role alone would pass on the provisional
		// label and the click would race the hydration.
		const manager = () =>
			canvas
				.getAllByRole('button')
				.find((button) => button.textContent?.includes('primary at Initech'));
		await waitFor(() => expect(manager()).toBeTruthy(), { timeout: HYDRATION_TIMEOUT });
		await userEvent.click(manager()!);
		await waitFor(() => expect(title('primary at Initech')).toBeVisible());
		// First Escape: back to the first document, drawer still open.
		await userEvent.keyboard('{Escape}');
		await waitFor(() => expect(title('secondary at Initech')).toBeVisible());
		// Second Escape: the stack holds one entry — the drawer closes.
		await userEvent.keyboard('{Escape}');
		await waitFor(() =>
			expect(canvas.queryByRole('link', { name: m.doc_peek_open_aria() })).toBeNull()
		);
	}}
>
	{#snippet template()}
		<CanFixture manifest={{ 'crm.CompanyMembership': ['update'] }}>
			{#await ensureLinkedSeed() then ids}
				<div style="min-height: 480px; padding: 16px;">
					<QuickViewHost {driver} rootDef={STUB_ROOT_DEF} rootParentDocId="crm.Company">
						{#snippet trigger(api)}
							<button
								type="button"
								onclick={() =>
									api.openReference({ domain: 'crm', doctype: 'CompanyMembership', id: ids.first })}
							>
								Open linked document
							</button>
						{/snippet}
					</QuickViewHost>
				</div>
			{/await}
		</CanFixture>
	{/snippet}
</Story>

<!--
	The identity block shows the creating and last-writing actors from the
	document meta (`created_by` / `last_updated_by`). A bare account ULID backed
	by an `iam.Account` row resolves to that account's display label; a machine
	principal renders the localized system label, never a raw id.
-->
<Story
	name="ShowsCreatedAndLastUpdatedBy"
	play={async () => {
		await ensureActorSeed();
		const canvas = within(document.body);
		await userEvent.click(canvas.getByRole('button', { name: 'Open actor document' }));
		await waitFor(() => expect(canvas.getByText(m.common_last_updated_by())).toBeVisible());
		await waitFor(() => expect(canvas.getByText(m.common_created_by())).toBeVisible());
		// The account ULID resolves to its `iam.Account` label; the machine
		// principal renders the localized system label.
		await waitFor(() => expect(canvas.getByText(CREATOR_NAME)).toBeVisible(), {
			timeout: HYDRATION_TIMEOUT
		});
		await waitFor(() => expect(canvas.getByText(m.common_system())).toBeVisible());
		// The machine principal never renders as its raw principal name.
		expect(canvas.queryByText(EDITOR_ID)).toBeNull();
	}}
>
	{#snippet template()}
		<CanFixture manifest={{ 'crm.CompanyMembership': ['update'] }}>
			{#await ensureActorSeed() then id}
				<div style="min-height: 480px; padding: 16px;">
					<QuickViewHost {driver} rootDef={STUB_ROOT_DEF} rootParentDocId="crm.Company">
						{#snippet trigger(api)}
							<button
								type="button"
								onclick={() =>
									api.openReference({ domain: 'crm', doctype: 'CompanyMembership', id })}
							>
								Open actor document
							</button>
						{/snippet}
					</QuickViewHost>
				</div>
			{/await}
		</CanFixture>
	{/snippet}
</Story>
