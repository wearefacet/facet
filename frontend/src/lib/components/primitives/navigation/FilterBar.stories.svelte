<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, fireEvent, waitFor, within } from 'storybook/test';
	import FilterBar from './FilterBar.svelte';
	import { createMockDriver } from '$lib/datasource/mock-seed.js';
	import type { DataDriver, Domain } from '$lib/datasource/driver.js';
	import type { DataSource } from '$lib/datasource/interface.js';
	import { parseDoctypeDef, type DoctypeDef } from '$lib/doctype/types.js';

	const driver = createMockDriver();
	const rawDef = driver.getDoctypeDefinition('crm.Deal');
	const doctype: DoctypeDef | undefined = rawDef
		? parseDoctypeDef(rawDef as Record<string, unknown>)
		: undefined;

	// crm.Company declares a `search` template, so FilterBar renders its
	// search box for it (crm.Deal does not).
	const rawCompanyDef = driver.getDoctypeDefinition('crm.Company');
	const companyDoctype: DoctypeDef | undefined = rawCompanyDef
		? parseDoctypeDef(rawCompanyDef as Record<string, unknown>)
		: undefined;

	// crm.Activity carries `company_id` — a reference field with the equality
	// filter targeting crm.Company (seeded with Acme Corp and friends), so the
	// chip renders the server-driven reference combobox.
	const rawActivityDef = driver.getDoctypeDefinition('crm.Activity');
	const activityDoctype: DoctypeDef | undefined = rawActivityDef
		? parseDoctypeDef(rawActivityDef as Record<string, unknown>)
		: undefined;

	// Hand-built schema with a boolean field. No mock-seed doctype carries
	// one, and the boolean value control keys on the field type.
	const boolDoctype: DoctypeDef = {
		domain: 'crm',
		doctype: 'Flag',
		fields: [{ key: 'active', type: 'boolean', title: 'Active', operators: ['eq', 'ne'] }],
		children: [],
		actions: []
	};

	// Hand-built schema with a money field declaring the `currency`
	// capability, so the chip's operator dropdown offers the currency
	// operator beside the amount comparisons.
	const moneyDoctype: DoctypeDef = {
		domain: 'crm',
		doctype: 'Priced',
		fields: [
			{
				key: 'value',
				type: 'money',
				title: 'Deal Value',
				operators: ['eq', 'gt', 'gte', 'lt', 'lte', 'between', 'currency']
			}
		],
		children: [],
		actions: []
	};

	// Hand-built schema with a plain text field, so a chip can pin a free-text
	// value (the enum/boolean/money types render dropdowns, not text inputs).
	const textDoctype: DoctypeDef = {
		domain: 'crm',
		doctype: 'Note',
		fields: [
			{ key: 'summary', type: 'string', title: 'Summary', operators: ['eq', 'ne', 'match'] }
		],
		children: [],
		actions: []
	};

	/** A value far past the 24ch chip sizing cap — the ellipsis story pins it. */
	const LONG_VALUE = 'Renewal follow up with the procurement and legal teams';

	const { Story } = defineMeta({
		title: 'Components/Primitives/Navigation/FilterBar',
		component: FilterBar,
		tags: ['autodocs'],
		args: {
			driver,
			doctype
		}
	});

	// Spy capture for the search story (reset inside the play function) —
	// the `onFilterChange` seam, mirroring the driver's `listCalls` pattern.
	const searchFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the not-equal story (same seam).
	const neFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the greater/less story (same seam).
	const gtltFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the add-filter menu story (same seam).
	const addFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the `in` multi-select story (same seam).
	const inFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the boolean dropdown story (same seam).
	const booleanFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the currency picker story (same seam).
	const currencyFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the reference combobox story (same seam).
	const refFilterCalls: Array<Record<string, unknown>> = [];
	// Spy capture for the reference multi-pick story (same seam).
	const refMultiFilterCalls: Array<Record<string, unknown>> = [];
	/** Small settle budget for portalled dropdown interactions. */
	const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

	/**
	 * Driver whose open-time (empty-query) Company page fetch resolves late —
	 * after a typed query has already landed. Harness for the per-key search
	 * guard in `FilterBar.runRefSearch`: without the guard the late unfiltered
	 * page would repaint the dropdown with rows the visible query does not
	 * match (the stale-list state that misled picks and tripped the blur
	 * commit check). `state.latePageDelivered` flips when the held page has
	 * been handed to the caller, so the play function can assert after the
	 * race point instead of guessing at timings.
	 */
	function outOfOrderCompanyDriver(): {
		driver: DataDriver;
		state: { latePageDelivered: boolean; queries: string[] };
	} {
		const inner = createMockDriver();
		const state = { latePageDelivered: false, queries: [] as string[] };
		const domain: Domain = {
			doctype: <T = Record<string, unknown>,>(name: string, seedData?: T[]): DataSource<T> => {
				const ds = inner.domain('crm').doctype<T>(name, seedData);
				if (name !== 'Company') return ds;
				const realList = ds.list.bind(ds);
				return Object.assign(ds, {
					list(params?: Parameters<typeof realList>[0]) {
						const filters = params?.filters ?? {};
						state.queries.push(String(filters['search'] ?? ''));
						if (Object.keys(filters).length > 0) return realList(params);
						// Hold the unfiltered page back past the typed query.
						return new Promise((resolve) => {
							setTimeout(() => {
								realList(params).then((res) => {
									state.latePageDelivered = true;
									resolve(res);
								});
							}, 2500);
						});
					}
				});
			}
		};
		return {
			driver: {
				domain: () => domain,
				getDoctypeDefinition: (qualifiedName) => inner.getDoctypeDefinition(qualifiedName)
			},
			state
		};
	}
	const race = outOfOrderCompanyDriver();

	/**
	 * Driver whose text search always fails while the open-time page fetch
	 * still works. Harness for the failed-search path: the dropdown must
	 * show the honest no-results state instead of keeping the previous page
	 * visible (rows the typed query does not match — the stale list that
	 * misled picks and tripped the blur commit check).
	 */
	function failingSearchDriver(): DataDriver {
		const inner = createMockDriver();
		const domain: Domain = {
			doctype: <T = Record<string, unknown>,>(name: string, seedData?: T[]): DataSource<T> => {
				const ds = inner.domain('crm').doctype<T>(name, seedData);
				if (name !== 'Company') return ds;
				const realList = ds.list.bind(ds);
				return Object.assign(ds, {
					list(params?: Parameters<typeof realList>[0]) {
						const filters = params?.filters ?? {};
						if (Object.keys(filters).length === 0) return realList(params);
						return Promise.reject(new Error('search unavailable'));
					}
				});
			}
		};
		return {
			domain: () => domain,
			getDoctypeDefinition: (qualifiedName) => inner.getDoctypeDefinition(qualifiedName)
		};
	}
	const failDriver = failingSearchDriver();

	/**
	 * Driver whose Company list carries a second document with the SAME
	 * display label but a distinct id — the two-bookings-for-one-client
	 * shape (a display_name template rendering a shared trait). Harness for
	 * the label disambiguation: the dropdown must distinguish the rows by
	 * id suffix so the pick (mouse or keyboard) is unambiguous.
	 */
	function duplicateLabelDriver(): DataDriver {
		const inner = createMockDriver();
		// The mock domain caches one DataSource per doctype, so wrapping `list`
		// on every resolve would stack the twin-append wrapper — a second
		// resolve makes one response carry the twin twice, and two identical
		// option values crash the dropdown's keyed each. Wrap exactly once.
		let companyListWrapped = false;
		const domain: Domain = {
			doctype: <T = Record<string, unknown>,>(name: string, seedData?: T[]): DataSource<T> => {
				const ds = inner.domain('crm').doctype<T>(name, seedData);
				if (name !== 'Company') return ds;
				if (!companyListWrapped) {
					companyListWrapped = true;
					const realList = ds.list.bind(ds);
					Object.assign(ds, {
						list(params?: Parameters<typeof realList>[0]) {
							return realList(params).then((res) => {
								const first = res.data[0];
								if (!first) return res;
								const twin = { ...first, meta: { ...first.meta, id: 'BK-2026-0012' } };
								return { ...res, data: [...res.data, twin] };
							});
						}
					});
				}
				return ds;
			}
		};
		return {
			domain: () => domain,
			getDoctypeDefinition: (qualifiedName) => inner.getDoctypeDefinition(qualifiedName)
		};
	}
	const dupDriver = duplicateLabelDriver();
</script>

<script lang="ts">
	import { userEvent } from 'storybook/test';
	import { filterBag, replaceBag } from './filter-bag.svelte.js';
</script>

<!--
	FilterBar is the reusable, schema-aware filter surface (search box +
	"+ Add filter" menu + one chip per active filter). It is used by the table
	toolbar and by the calendar view configuration. Filters are controlled:
	the parent owns the `filters` map and reflects it back through
	`onFilterChange`.
-->

<Story
	name="Empty"
	args={{
		filters: {},
		onFilterChange: (_next: Record<string, unknown>) => {}
	}}
/>

<Story
	name="WithActiveEnumFilter"
	args={{
		filters: { status__eq: 'open' },
		onFilterChange: (_next: Record<string, unknown>) => {}
	}}
/>

<Story
	name="UnknownOperatorDoesNotCrash"
	args={{
		filters: { status__bogus: 'open' },
		onFilterChange: (_next: Record<string, unknown>) => {}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// A malformed key (a deep link or a stale persisted view state) carries
		// an operator the toolbar does not know. The chip must still render —
		// the operator label falls back to the raw text instead of crashing the
		// page on the `fitCh` length read.
		await expect(canvas.getByText('Status')).toBeVisible();
		await expect(canvas.getAllByRole('combobox').length).toBeGreaterThan(0);
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar {doctype} {driver} filters={args.filters} onFilterChange={args.onFilterChange} />
		</div>
	{/snippet}
</Story>

<Story
	name="NotEqualOperator"
	args={{
		filters: { status__eq: 'open' },
		onFilterChange: (next: Record<string, unknown>) => {
			neFilterCalls.push({ ...next });
		}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		neFilterCalls.length = 0;
		// crm.Deal.status derives the full comparison family, so the chip's
		// operator dropdown offers the exclusion operator.
		const selects = canvas.getAllByRole('combobox');
		await userEvent.click(selects[0]);
		await sleep(60);
		// The dropdown portals to document.body — pick "is not" there.
		const body = within(document.body);
		await userEvent.click(body.getByRole('option', { name: 'is not' }));
		await sleep(40);
		// The filter key switched from `status__eq` to `status__ne` (the value
		// resets on an operator change — different operators need different
		// value shapes) and the operator trigger reads "is not".
		await waitFor(() => {
			const emitted = neFilterCalls.at(-1);
			expect(emitted && 'status__ne' in emitted).toBe(true);
			expect(emitted && 'status__eq' in emitted).toBe(false);
		});
		await expect(canvas.getByText('Status')).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar {doctype} {driver} filters={args.filters} onFilterChange={args.onFilterChange} />
		</div>
	{/snippet}
</Story>

<Story
	name="GreaterLessOperators"
	args={{
		filters: { probability__gt: '50' },
		onFilterChange: (next: Record<string, unknown>) => {
			gtltFilterCalls.push({ ...next });
		}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		gtltFilterCalls.length = 0;
		// crm.Deal.probability declares the comparison family, so the bar
		// offers the strict comparisons beside gte/lte. The chip renders the
		// field title and the '>' operator trigger over a number input.
		await expect(canvas.getByText('Probability')).toBeVisible();
		// The operator control is the shared Combobox-style Select — the
		// selected label renders as the input's value ('>'), not text content.
		const trigger = canvas.getByRole('combobox');
		await expect(trigger).toHaveValue('>');
		// Switching to '<' re-keys the filter from `probability__gt` to
		// `probability__lt` (the value resets — scalar shapes, new key).
		await userEvent.click(trigger);
		await sleep(60);
		// The dropdown portals to document.body — pick '<' there.
		const body = within(document.body);
		await userEvent.click(body.getByRole('option', { name: '<' }));
		await sleep(40);
		await waitFor(() => {
			const emitted = gtltFilterCalls.at(-1);
			expect(emitted && 'probability__lt' in emitted).toBe(true);
			expect(emitted && 'probability__gt' in emitted).toBe(false);
		});
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar {doctype} {driver} filters={args.filters} onFilterChange={args.onFilterChange} />
		</div>
	{/snippet}
</Story>

<Story
	name="AddFilterClosesMenu"
	args={{
		filters: {},
		onFilterChange: (next: Record<string, unknown>) => {
			addFilterCalls.push({ ...next });
		}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		addFilterCalls.length = 0;
		// Open the "+ Add filter" menu — it portals to document.body.
		await userEvent.click(canvas.getByRole('button', { name: '+ Add filter' }));
		await sleep(60);
		const body = within(document.body);
		const item = body.getByRole('menuitem', { name: 'Status' });
		await userEvent.click(item);
		// Picking a field emits the chip's initial filter…
		await waitFor(() => {
			const emitted = addFilterCalls.at(-1);
			expect(emitted && 'status__eq' in emitted).toBe(true);
		});
		// …and closes the menu — the toolbar row is usable again without
		// Escape or an outside click.
		await waitFor(() => {
			expect(body.queryByRole('menuitem', { name: 'Status' })).toBeNull();
		});
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar {doctype} {driver} filters={args.filters} onFilterChange={args.onFilterChange} />
		</div>
	{/snippet}
</Story>

<Story
	name="InOperatorMultiSelect"
	args={{
		filters: { status__in: [] }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		inFilterCalls.length = 0;
		await expect(canvas.getByText('Status')).toBeVisible();
		// The multi-select trigger is a Bits UI select button — `role="combobox"`
		// with the caller's `aria-label` and `aria-haspopup` (the field select next
		// to it is a combobox input that shares the chip label but has no popup).
		// It opens the portalled listbox; the empty selection shows the placeholder.
		const trigger = canvas
			.getAllByRole('combobox', { name: 'Filter values for Status' })
			.find((el) => el.getAttribute('aria-haspopup') === 'listbox')!;
		await expect(trigger).toHaveTextContent('Pick…');
		await userEvent.click(trigger);
		await sleep(60);
		const body = within(document.body);
		// Multi-select two values — the menu stays open between picks.
		await userEvent.click(body.getByRole('option', { name: 'Open' }));
		await sleep(40);
		await userEvent.click(body.getByRole('option', { name: 'Won' }));
		await sleep(40);
		// Selections emit as the `status__in` array (order-insensitive — the
		// backend `= ANY(ARRAY[...])` compares membership, not order).
		await waitFor(() => {
			const emitted = inFilterCalls.at(-1)?.['status__in'];
			expect(Array.isArray(emitted)).toBe(true);
			expect((emitted as string[]).slice().sort()).toEqual(['open', 'won'].sort());
		});
		// The trigger shows the picked labels.
		await expect(trigger).toHaveTextContent('Open');
		// Close the menu, then switch the operator away — the array key drops
		// and the scalar shape takes over with a fresh initial value. Both the
		// field select and the multi-select trigger are comboboxes once a value
		// is picked, so the field select is the one without a popup.
		await userEvent.keyboard('{Escape}');
		await sleep(40);
		const fieldSelect = canvas
			.getAllByRole('combobox')
			.find((el) => !el.hasAttribute('aria-haspopup'))!;
		await userEvent.click(fieldSelect);
		await sleep(60);
		await userEvent.click(body.getByRole('option', { name: 'is' }));
		await sleep(40);
		await waitFor(() => {
			const emitted = inFilterCalls.at(-1);
			expect(emitted && 'status__in' in emitted).toBe(false);
			expect(emitted?.['status__eq']).toBe('');
		});
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				{doctype}
				{driver}
				filters={bag}
				onFilterChange={(next) => {
					// Record the emission (the assertion seam) and reflect it back
					// into the bag — the controlled contract a real parent keeps.
					inFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="BooleanValueDropdown"
	args={{
		filters: { active__eq: 'true' },
		onFilterChange: (next: Record<string, unknown>) => {
			booleanFilterCalls.push({ ...next });
		}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		booleanFilterCalls.length = 0;
		// A boolean chip reads 'is' / 'is not' (the enum/reference words) and
		// renders the value as a True/False dropdown — no free-text 'true'.
		await expect(canvas.getByText('Active')).toBeVisible();
		const selects = canvas.getAllByRole('combobox');
		await expect(selects[0]).toHaveValue('is');
		await expect(selects[1]).toHaveValue('True');
		// Picking 'False' emits the string 'false' — the same wire form a
		// typed 'true'/'false' text filter always produced.
		await userEvent.click(selects[1]);
		await sleep(60);
		// The dropdown portals to document.body — pick 'False' there.
		const body = within(document.body);
		await userEvent.click(body.getByRole('option', { name: 'False' }));
		await sleep(40);
		await waitFor(() => {
			expect(booleanFilterCalls.at(-1)?.['active__eq']).toBe('false');
		});
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={boolDoctype}
				{driver}
				filters={args.filters}
				onFilterChange={args.onFilterChange}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="CurrencyValuePicker"
	args={{
		doctype: moneyDoctype,
		filters: { value__currency: 'EUR' },
		onFilterChange: (next: Record<string, unknown>) => {
			currencyFilterCalls.push({ ...next });
		}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		currencyFilterCalls.length = 0;
		// The currency chip renders the field title over the 'is' operator and
		// a currency dropdown seeded with the stored ticker.
		await expect(canvas.getByText('Deal Value')).toBeVisible();
		const selects = canvas.getAllByRole('combobox');
		await expect(selects[0]).toHaveValue('is');
		// Picking a ticker emits it as the `value__currency` value — the wire
		// form the backend money clause compares against the stored currency
		// member (and the mock mirrors).
		await userEvent.click(selects[1]);
		await sleep(60);
		const body = within(document.body);
		// The currency registry labels the option by its display name ('US
		// Dollar'), not the bare ticker; picking it emits the ticker as the
		// `value__currency` value.
		await userEvent.click(body.getByRole('option', { name: 'US Dollar' }));
		await sleep(40);
		await waitFor(() => {
			expect(currencyFilterCalls.at(-1)?.['value__currency']).toBe('USD');
		});
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={moneyDoctype}
				{driver}
				filters={args.filters}
				onFilterChange={args.onFilterChange}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="LongValueClipsWithEllipsis"
	args={{
		doctype: textDoctype,
		filters: { summary__match: LONG_VALUE },
		onFilterChange: (_next: Record<string, unknown>) => {}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// A `match` on a string field renders the plain text value control.
		const value = canvas.getByRole('textbox', { name: /Summary/ }) as HTMLInputElement;
		await expect(value).toHaveValue(LONG_VALUE);
		// The 55-char value is far past the 24ch sizing cap: the input stops at
		// the cap and clips (scrollWidth past clientWidth), so the unfocused
		// control shows the `text-overflow: ellipsis` marker.
		expect(value.scrollWidth).toBeGreaterThan(value.clientWidth);
		expect(parseFloat(getComputedStyle(value).width)).toBeLessThan(200);
		// The operator control sizes to its label ('contains') — far under the
		// form-control default width it rendered at before.
		const operator = canvas.getByRole('combobox') as HTMLInputElement;
		await expect(operator).toHaveValue('contains');
		expect(parseFloat(getComputedStyle(operator).width)).toBeLessThan(120);
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={textDoctype}
				{driver}
				filters={args.filters}
				onFilterChange={args.onFilterChange}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceValuePicker"
	args={{
		doctype: activityDoctype,
		filters: { company_id__eq: '' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		refFilterCalls.length = 0;
		// The reference chip renders the field title over the 'is' operator and
		// a server-driven combobox as the value control.
		await expect(canvas.getByText('Company')).toBeVisible();
		const selects = canvas.getAllByRole('combobox');
		await expect(selects[0]).toHaveValue('is');
		const input = selects[1] as HTMLInputElement;
		// Focusing opens the dropdown and fires the empty-query page fetch.
		await userEvent.click(input);
		const body = within(document.body);
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		});
		// Narrowing by typing exercises the debounced server search path.
		await userEvent.type(input, ' Ac');
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		});
		// Picking an option commits the referenced document's id…
		await userEvent.click(body.getByRole('option', { name: 'Acme Corp' }));
		await sleep(40);
		await waitFor(() => {
			expect(refFilterCalls.at(-1)?.['company_id__eq']).toBe('crm.Company.1');
		});
		// …and blurring must not flag the committed label as a failed typed
		// commit (B-290): the input shows the selected label, with no error.
		await userEvent.tab();
		await sleep(40);
		await expect(input).toHaveValue('Acme Corp');
		expect(canvas.queryByText('No exact match. Pick an option from the list.')).toBeNull();
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				{driver}
				filters={bag}
				onFilterChange={(next) => {
					// Record the emission (the assertion seam) and reflect it back
					// into the bag — the controlled contract a real parent keeps.
					refFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceMultiValuePicker"
	args={{
		doctype: activityDoctype,
		filters: { company_id__in: [] }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		refMultiFilterCalls.length = 0;
		// The reference chip renders the field title over the 'is in' operator
		// and a multi-reference picker as the value control.
		await expect(canvas.getByText('Company')).toBeVisible();
		const combos = canvas.getAllByRole('combobox');
		await expect(combos[0]).toHaveValue('is in');
		const input = combos[1] as HTMLInputElement;
		// Focusing opens the dropdown and fires the empty-query page fetch.
		await userEvent.click(input);
		const body = within(document.body);
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		});
		// A pick appends to the `company_id__in` array and renders a capsule.
		await userEvent.click(body.getByRole('option', { name: 'Acme Corp' }));
		await sleep(40);
		await waitFor(() => {
			const emitted = refMultiFilterCalls.at(-1)?.['company_id__in'];
			expect(emitted).toEqual(['crm.Company.1']);
		});
		// Removing the capsule empties the array again. The capsule labels by
		// the resolved display name once it lands; target by the provisional id
		// label so the assertion does not race that hydration.
		await userEvent.click(canvas.getByRole('button', { name: /^Remove (?!filter$)/ }));
		await sleep(40);
		await waitFor(() => {
			expect(refMultiFilterCalls.at(-1)?.['company_id__in']).toEqual([]);
		});
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				{driver}
				filters={bag}
				onFilterChange={(next) => {
					refMultiFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceTypedExactLabelCommits"
	args={{
		doctype: activityDoctype,
		filters: { company_id__eq: '' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		refFilterCalls.length = 0;
		const input = canvas.getAllByRole('combobox')[1] as HTMLInputElement;
		await userEvent.click(input);
		// Type the full label without ever clicking an option, then blur: the
		// typed text names exactly one result, so the blur commit must bind it
		// (B-290) instead of flagging 'No exact match'.
		await userEvent.type(input, 'Acme Corp');
		// Give the debounced server search time to land before blurring.
		const body = within(document.body);
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		});
		await userEvent.tab();
		await sleep(40);
		await waitFor(() => {
			expect(refFilterCalls.at(-1)?.['company_id__eq']).toBe('crm.Company.1');
		});
		expect(canvas.queryByText('No exact match. Pick an option from the list.')).toBeNull();
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				{driver}
				filters={bag}
				onFilterChange={(next) => {
					refFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceSearchDropsStaleResponse"
	args={{
		doctype: activityDoctype,
		filters: { company_id__eq: '' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		refFilterCalls.length = 0;
		// A vitest retry re-runs the play on the SAME mounted bar — reset the
		// harness signal and force the chip input back to an empty query so
		// this attempt issues its own open-time page fetch.
		race.state.latePageDelivered = false;
		race.state.queries.length = 0;
		const input = canvas.getAllByRole('combobox')[1] as HTMLInputElement;
		// Focus (opens the dropdown) and empty the input — on a retry the
		// previous attempt's committed label would suppress the empty query.
		await userEvent.type(input, 'x');
		await userEvent.clear(input);
		// Wait until the open-time page fetch is actually issued — the debounce
		// and effect scheduling are not play-observable timings, and typing
		// before issuance would cancel the fetch the race depends on.
		await waitFor(() => {
			expect(race.state.queries).toContain('');
		});
		// Issue the typed query while the page fetch is still held back: it
		// lands first and must keep owning the dropdown.
		await userEvent.type(input, ' Ac');
		const body = within(document.body);
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		});
		// Wait until the held-back unfiltered page has actually been delivered
		// to the bar (the hold outlives waitFor's 1s default — pass a budget
		// that covers it): the dropdown must not repaint with it…
		await waitFor(
			() => {
				expect(race.state.latePageDelivered).toBe(true);
			},
			{ timeout: 6000 }
		);
		expect(body.queryByRole('option', { name: 'Globex Inc' })).toBeNull();
		await expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		// …and picking the visible match still commits its id.
		await userEvent.click(body.getByRole('option', { name: 'Acme Corp' }));
		await sleep(40);
		await waitFor(() => {
			expect(refFilterCalls.at(-1)?.['company_id__eq']).toBe('crm.Company.1');
		});
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				driver={race.driver}
				filters={bag}
				onFilterChange={(next) => {
					refFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceFailedSearchShowsNoResults"
	args={{
		doctype: activityDoctype,
		filters: { company_id__eq: '' }
	}}
	parameters={{
		// The story ends on the open, emptied dropdown — an empty listbox
		// trips axe's aria-required-children. Same known ReferencePicker
		// surface violation the other embedders inherit (audit 22).
		a11y: { test: 'todo' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const input = canvas.getAllByRole('combobox')[1] as HTMLInputElement;
		await userEvent.click(input);
		const body = within(document.body);
		// The open-time page lands — the dropdown lists the target's rows.
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
		});
		// A failing search (the backend answering 422 for an unsupported
		// operator, a network hiccup, …) replaces the visible page with the
		// honest no-results state — the stale rows the query does not match
		// must never survive the failure.
		await userEvent.type(input, 'zz');
		await waitFor(() => {
			expect(body.getByText('No options')).toBeVisible();
		});
		expect(body.queryByRole('option', { name: 'Acme Corp' })).toBeNull();
	}}
>
	{#snippet template(args)}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				driver={failDriver}
				filters={args.filters}
				onFilterChange={(_next: Record<string, unknown>) => {}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceKeyboardSelect"
	args={{
		doctype: activityDoctype,
		filters: { company_id__eq: '' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		refFilterCalls.length = 0;
		const input = canvas.getAllByRole('combobox')[1] as HTMLInputElement;
		await userEvent.type(input, 'o');
		const body = within(document.body);
		// 'o' matches two companies (Acme Corp, Globex Inc) — wait for both.
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp' })).toBeVisible();
			expect(body.getByRole('option', { name: 'Globex Inc' })).toBeVisible();
		});
		// Bits highlights the first option as soon as the list renders; one
		// ArrowDown moves the highlight to the second row and Enter confirms
		// it. The committed id names Globex — proof the highlight moved off
		// the auto-highlighted first row and Enter confirmed the moved one.
		await userEvent.keyboard('{ArrowDown}');
		await userEvent.keyboard('{Enter}');
		await sleep(40);
		await waitFor(() => {
			expect(refFilterCalls.at(-1)?.['company_id__eq']).toBe('crm.Company.2');
		});
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				{driver}
				filters={bag}
				onFilterChange={(next) => {
					refFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceDuplicateLabelsDisambiguated"
	args={{
		doctype: activityDoctype,
		filters: { company_id__eq: '' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		refFilterCalls.length = 0;
		const input = canvas.getAllByRole('combobox')[1] as HTMLInputElement;
		await userEvent.type(input, ' Ac');
		const body = within(document.body);
		// The list carries two documents with the same display label — the
		// dropdown must distinguish them by id suffix…
		await waitFor(() => {
			expect(body.getByRole('option', { name: 'Acme Corp (crm.Company.1)' })).toBeVisible();
			expect(body.getByRole('option', { name: 'Acme Corp (BK-2026-0012)' })).toBeVisible();
		});
		// …and each row stays individually pickable — the suffixed twin
		// commits its own id, not its label twin's.
		await userEvent.click(body.getByRole('option', { name: 'Acme Corp (BK-2026-0012)' }));
		await sleep(40);
		await waitFor(() => {
			expect(refFilterCalls.at(-1)?.['company_id__eq']).toBe('BK-2026-0012');
		});
	}}
>
	{#snippet template(args)}
		{@const bag = filterBag(args.filters ?? {})}
		<div style="padding: 24px; background: var(--ground);">
			<FilterBar
				doctype={args.doctype}
				driver={dupDriver}
				filters={bag}
				onFilterChange={(next) => {
					refFilterCalls.push({ ...next });
					replaceBag(bag, next);
				}}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="SearchEmitsBareSearchKey"
	args={{
		doctype: companyDoctype,
		filters: {},
		onFilterChange: (next: Record<string, unknown>) => {
			searchFilterCalls.push({ ...next });
		}
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const input = await canvas.findByPlaceholderText('Search…');

		searchFilterCalls.length = 0;
		await fireEvent.input(input, { target: { value: 'acme' } });

		// The search box debounces (~250 ms) before emitting. The emitted
		// key must be the bare `search` operator — a suffixed form
		// (`search__match`, …) is not a production of the filter grammar.
		await waitFor(() => {
			const emitted = searchFilterCalls.at(-1);
			expect(emitted?.['search']).toBe('acme');
			expect(emitted && 'search__match' in emitted).toBe(false);
		});
	}}
/>
