<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, within, waitFor } from 'storybook/test';
	import DvtCapsule from './DvtCapsule.svelte';
	import { MockDataDriver } from '$lib/datasource/MockDriver.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { DoctypeDef } from '$lib/doctype/types.js';
	import type { DocumentMeta } from '$lib/datasource/types';

	const { Story } = defineMeta({
		title: 'Components/Features/DocumentView/DvtCapsule',
		component: DvtCapsule,
		tags: ['autodocs'],
		argTypes: {
			template: { control: 'object' },
			document: { control: 'object' }
		}
	});

	function doc(data: Record<string, unknown>) {
		return {
			data,
			meta: {
				id: 'test.1',
				mid: 'test.1',
				domain: 'test',
				doc_type: 'Test',
				version: 1,
				schema_version: 1,
				created_at: '2025-01-01T00:00:00Z',
				updated_at: '2025-01-01T00:00:00Z'
			} satisfies DocumentMeta
		};
	}

	/** A def with a single reference field to `shop.Brand`. */
	const refDef: DoctypeDef = {
		domain: 'shop',
		doctype: 'Product',
		fields: [{ key: 'brand', type: 'reference', doctype: 'shop.Brand' }],
		children: [],
		actions: []
	};

	/** Driver with one seeded `shop.Brand` row — the reference resolves to its
	 *  display name (`Acme Brand`) once the capsule hydrates. */
	function refDriver(): DataDriver {
		const driver = new MockDataDriver();
		driver.domain('shop').doctype('Brand', [{ id: 'brand-1', name: 'Acme Brand' }]);
		return driver;
	}
	const seeded = refDriver();

	/** A def whose `status` enum declares a label that differs from the
	 *  humanized key — the peek header chip and the capsule must agree. */
	const enumDef: DoctypeDef = {
		domain: 'iam',
		doctype: 'Account',
		fields: [
			{
				key: 'status',
				type: 'enum',
				values: [{ key: 'pending', label: 'Awaiting review' }]
			}
		],
		children: [],
		actions: []
	};
</script>

<Story
	name="FieldValue"
	args={{
		template: { type: 'capsule', value: '$employee_id' },
		document: doc({ employee_id: 'EMP-0042' })
	}}
>
	{#snippet template(args)}
		<div class="dvt-story-frame">
			<DvtCapsule template={args.template} document={args.document} />
		</div>
	{/snippet}
</Story>

<Story
	name="EnumShowsDeclaredLabel"
	args={{
		template: { type: 'capsule', value: '$status' },
		document: doc({ status: 'pending' })
	}}
	play={async ({ canvasElement }) => {
		// The declared `values[].label` wins over the humanized key, matching
		// the peek header's status chip.
		const canvas = within(canvasElement);
		await waitFor(() => expect(canvas.getByText('Awaiting review')).toBeVisible());
		await expect(canvas.queryByText('pending')).toBeNull();
	}}
>
	{#snippet template(args)}
		<div class="dvt-story-frame">
			<DvtCapsule template={args.template} document={args.document} def={enumDef} />
		</div>
	{/snippet}
</Story>

<Story
	name="LiteralText"
	args={{
		template: { type: 'capsule', value: 'New' },
		document: doc({})
	}}
>
	{#snippet template(args)}
		<div class="dvt-story-frame">
			<DvtCapsule template={args.template} document={args.document} />
		</div>
	{/snippet}
</Story>

<Story
	name="InterpolatedText"
	args={{
		template: { type: 'capsule', value: '$status' },
		document: doc({ status: 'active' })
	}}
>
	{#snippet template(args)}
		<div class="dvt-story-frame">
			<DvtCapsule template={args.template} document={args.document} />
		</div>
	{/snippet}
</Story>

<Story
	name="MissingField"
	args={{
		template: { type: 'capsule', value: '$missing_field' },
		document: doc({ name: 'Alice' })
	}}
	play={({ canvasElement }) => {
		// An empty resolution renders nothing — no empty pill shell.
		expect(canvasElement.querySelector('.dvt-capsule')).toBeNull();
	}}
>
	{#snippet template(args)}
		<div class="dvt-story-frame">
			<DvtCapsule template={args.template} document={args.document} />
		</div>
	{/snippet}
</Story>

<!-- Long label is truncated to 32 chars with an ellipsis, and the full value
     is exposed via the hover `title` so AT and tooltips can still read it. -->
<Story
	name="TruncatedLabel"
	args={{
		template: { type: 'capsule', value: '$project_name' },
		document: doc({
			project_name: 'Northwind Traders International Logistics Division — West Coast Hub'
		})
	}}
	play={({ canvasElement }) => {
		const capsule = canvasElement.querySelector('.dvt-capsule') as HTMLElement;
		expect(capsule).not.toBeNull();
		// Visible label is truncated and ends with the ellipsis.
		expect(capsule.textContent ?? '').toContain('…');
		expect((capsule.textContent ?? '').length).toBeLessThan(60);
		// The full label is preserved as the hover tooltip title.
		expect(capsule.getAttribute('title')).toBe(
			'Northwind Traders International Logistics Division — West Coast Hub'
		);
	}}
>
	{#snippet template(args)}
		<div class="dvt-story-frame">
			<DvtCapsule template={args.template} document={args.document} />
		</div>
	{/snippet}
</Story>

<Story
	name="ReferenceHydratesDisplayName"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// F10-06: a capsule bound to a reference field hydrates the target's
		// display name — the raw stored id never shows.
		await waitFor(() => expect(canvas.getByText('Acme Brand')).toBeVisible());
		expect(canvas.queryByText('shop.Brand.brand-1')).toBeNull();
	}}
>
	{#snippet template()}
		<div class="dvt-story-frame">
			<DvtCapsule
				template={{ type: 'capsule', value: '$brand' }}
				document={doc({ brand: 'shop.Brand.brand-1' })}
				def={refDef}
				driver={seeded}
			/>
		</div>
	{/snippet}
</Story>

<style>
	.dvt-story-frame {
		display: block;
		width: 100%;
		max-width: 720px;
		margin: 0 auto;
		padding: 24px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		box-shadow: var(--sh-1);
		min-height: 120px;
	}
</style>
