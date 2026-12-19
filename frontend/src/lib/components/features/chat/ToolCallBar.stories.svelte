<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, userEvent, within } from 'storybook/test';
	import ToolCallBar from './ToolCallBar.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Chat/ToolCallBar',
		component: ToolCallBar,
		tags: ['autodocs'],
		argTypes: {
			status: {
				control: 'select',
				options: ['running', 'ok', 'error']
			}
		}
	});

	const CREATED_DOCUMENT = JSON.stringify({
		ok: true,
		data: {
			data: { name: 'Ada Lovelace', email: 'ada@example.tld' },
			meta: {
				id: 'MEM-2026-0001',
				domain: 'crm',
				doc_type: 'TodoMember',
				display_name: 'ada@example.tld'
			}
		}
	});

	const CHECKED_DOMAIN = JSON.stringify({
		ok: true,
		data: {
			domain: '_06h8nyhcg59',
			domain_issues: [],
			doctypes: [
				{
					doctype_id: '_06h8nyhcg59.Todo',
					issue_count: 1,
					issues: [{ severity: 'warning', category: 'publish_gate', message: 'Bump schema' }],
					notices: []
				}
			]
		}
	});

	const CLEAN_DOMAIN = JSON.stringify({
		ok: true,
		data: { domain: '_06h8nyhcg59', domain_issues: [], doctypes: [] }
	});
</script>

<Story
	name="CreatedDocument"
	args={{
		name: 'create_document',
		detail: 'domain=crm, doctype=TodoMember',
		result: CREATED_DOCUMENT,
		status: 'ok'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Created a document')).toBeVisible();
		await expect(canvas.getByText('Todo Member ada@example.tld')).toBeVisible();
		await expect(canvas.getByText('Done')).toBeVisible();
		// The technical tool name stays hidden until the disclosure opens.
		const details = canvasElement.querySelector('details.trace') as HTMLDetailsElement;
		await expect(details.open).toBe(false);
		await expect(canvas.getByText('create_document')).not.toBeVisible();
		await userEvent.click(canvas.getByText('Created a document'));
		await expect(details.open).toBe(true);
		await expect(canvas.getByText('create_document')).toBeVisible();
	}}
/>

<Story
	name="CheckedDomainWithIssues"
	args={{
		name: 'check_domain',
		result: CHECKED_DOMAIN,
		status: 'ok'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Checked the setup')).toBeVisible();
		await expect(canvas.getByText('found something to fix')).toBeVisible();
		await expect(canvas.getByText('1 issue')).toBeVisible();
		await expect(canvasElement.querySelector('details.trace')).toHaveAttribute('data-tone', 'warn');
	}}
/>

<Story
	name="CheckedDomainClean"
	args={{
		name: 'check_domain',
		result: CLEAN_DOMAIN,
		status: 'ok'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Checked the setup')).toBeVisible();
		await expect(canvas.getByText('no issues found')).toBeVisible();
		await expect(canvas.getByText('Done')).toBeVisible();
		await expect(canvasElement.querySelector('details.trace')).toHaveAttribute('data-tone', 'ok');
	}}
/>

<Story
	name="Running"
	args={{
		name: 'list_documents',
		detail: 'domain=crm, doctype=Customer',
		status: 'running'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Action in progress…')).toBeVisible();
		await expect(canvas.getByText('Working…')).toBeVisible();
	}}
/>

<Story
	name="Error"
	args={{
		name: 'update_doctype',
		detail: 'doctype_id=logistics.Shipment',
		result: 'validation failed',
		status: 'error'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Updated the document type')).toBeVisible();
		await expect(canvas.getByText('Failed')).toBeVisible();
		await expect(canvasElement.querySelector('details.trace')).toHaveAttribute(
			'data-tone',
			'danger'
		);
	}}
/>

<Story
	name="Minimal"
	args={{
		name: 'whoami',
		status: 'ok'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Checked your access')).toBeVisible();
		await expect(canvas.getByText('Done')).toBeVisible();
	}}
/>

<Story
	name="LongResult"
	args={{
		name: 'list_domains',
		result: JSON.stringify(
			{
				ok: true,
				data: {
					domains: [
						{ name: 'crm', description: 'Customer relationship management' },
						{ name: 'logistics', description: 'Shipments and carriers' },
						{ name: 'core', description: 'System domain' }
					]
				}
			},
			null,
			2
		),
		status: 'ok'
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Listed the domains')).toBeVisible();
		await expect(canvas.getByText('3 results')).toBeVisible();
		await userEvent.click(canvas.getByText('Listed the domains'));
		await expect(canvas.getByText('list_domains')).toBeVisible();
	}}
/>
