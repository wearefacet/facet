<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, userEvent, waitFor, within } from 'storybook/test';
	import DvtAction from './DvtAction.svelte';
	import CanFixture from '../admin/CanFixture.svelte';
	import { MockDataDriver } from '$lib/datasource/MockDriver.js';
	import { parseDoctypeDef } from '$lib/doctype/types.js';
	import type { DoctypeDef } from '$lib/doctype/types.js';
	import type { DocumentMeta } from '$lib/datasource/types';
	import type { ActionNode } from '$lib/template-types';

	const { Story } = defineMeta({
		title: 'Components/Features/DocumentView/DvtAction',
		component: DvtAction,
		tags: ['autodocs']
	});

	/** A driver with a `test.Ticket` doctype that declares a `close` action. */
	function buildDriver(): { driver: MockDataDriver; def: DoctypeDef } {
		const driver = new MockDataDriver();
		driver.registerDoctype('test', 'Ticket', {
			doctype: 'Ticket',
			domain: 'test',
			schema_version: 1,
			fields: {
				title: { type: 'string' },
				status: { type: 'string' }
			},
			actions: {
				close: { args: {} }
			}
		});
		const def = parseDoctypeDef(
			driver.getDoctypeDefinition('test.Ticket') as Record<string, unknown>
		);
		const docId = 'test.Ticket.1';
		driver.domain('test').doctype('Ticket', [{ id: docId, title: 'Printer jam', status: 'open' }]);
		// Register the action handler — the mock merges the returned content
		// back into the document.
		const ds = driver.domain('test').doctype('Ticket') as unknown as {
			onAction: (
				name: string,
				h: (doc: unknown, args: Record<string, unknown>) => Record<string, unknown>
			) => void;
		};
		ds.onAction('close', (d) => ({
			...(d as { content: Record<string, unknown> }).content,
			status: 'closed'
		}));
		return { driver, def };
	}

	const granted = { 'test.Ticket': ['close'] };
	const { driver: closeDriver, def: ticketDef } = buildDriver();

	function doc(data: Record<string, unknown>): {
		data: Record<string, unknown>;
		meta: DocumentMeta;
	} {
		return {
			data,
			meta: {
				id: 'test.Ticket.1',
				mid: 'test.Ticket.1',
				domain: 'test',
				doc_type: 'Ticket',
				version: 1,
				schema_version: 1,
				created_at: '2025-01-01T00:00:00Z',
				updated_at: '2025-01-01T00:00:00Z'
			} satisfies DocumentMeta
		};
	}

	const node: ActionNode = { type: 'action', action: 'close', label: 'Close ticket' };
</script>

<Story
	name="Granted — button renders and runs the action"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const button = canvas.getByRole('button', { name: 'Close ticket' });
		await expect(button).toBeVisible();
		await userEvent.click(button);
		// The mock action returns `status: closed`; the handler fires without
		// an error banner.
		await waitFor(() => expect(canvas.queryByRole('alert')).toBeNull());
	}}
>
	{#snippet template()}
		<CanFixture manifest={granted}>
			<div style="padding: 24px;">
				<DvtAction
					template={node}
					document={doc({ title: 'Printer jam', status: 'open' })}
					driver={closeDriver}
					def={ticketDef}
				/>
			</div>
		</CanFixture>
	{/snippet}
</Story>

<Story
	name="No grant — node renders nothing"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.queryByRole('button')).toBeNull();
	}}
>
	{#snippet template()}
		<CanFixture manifest={null}>
			<div style="padding: 24px;">
				<DvtAction
					template={node}
					document={doc({ title: 'Printer jam', status: 'open' })}
					driver={closeDriver}
					def={ticketDef}
				/>
			</div>
		</CanFixture>
	{/snippet}
</Story>

<Story
	name="Unknown action — node renders nothing"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.queryByRole('button')).toBeNull();
	}}
>
	{#snippet template()}
		<CanFixture manifest={{ 'test.Ticket': ['nope'] }}>
			<div style="padding: 24px;">
				<DvtAction
					template={{ type: 'action', action: 'nope', label: 'Nope' }}
					document={doc({ title: 'Printer jam', status: 'open' })}
					driver={closeDriver}
					def={ticketDef}
				/>
			</div>
		</CanFixture>
	{/snippet}
</Story>
