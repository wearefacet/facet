// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import * as m from '$lib/paraglide/messages';
import { describeToolCall, humanizeIdentifier, iconForTool } from './tool-call-display.js';

function envelope(data: unknown): string {
	return JSON.stringify({ ok: true, data });
}

function registryEnvelope(data: unknown, meta: Record<string, unknown>): string {
	return JSON.stringify({ ok: true, data: { data, meta } });
}

describe('describeToolCall — resolved output labels', () => {
	it('uses the registry document metadata for create_document', () => {
		const display = describeToolCall({
			name: 'create_document',
			status: 'ok',
			result: registryEnvelope(
				{ name: 'Ada' },
				{
					id: 'MEM-2026-0001',
					domain: 'crm',
					doc_type: 'TodoMember',
					display_name: 'ada@example.tld'
				}
			)
		});
		expect(display.label).toBe(m.assistant_tool_create_document());
		expect(display.context).toBe('Todo Member ada@example.tld');
		expect(display.icon).toBe('plus');
		expect(display.statusLabel).toBe(m.assistant_tool_ok());
		expect(display.tone).toBe('ok');
	});

	it('opens a domain-builder document by its result doc_id', () => {
		const display = describeToolCall({
			name: 'get_document',
			status: 'ok',
			result: envelope({
				doc_id: 'MEM-2026-0001',
				content: { name: 'Ada Lovelace' }
			})
		});
		expect(display.label).toBe(m.assistant_tool_get_document());
		expect(display.context).toBe('Ada Lovelace');
		expect(display.icon).toBe('eye');
	});

	it('labels a doctype creation from its result doctype_id', () => {
		const display = describeToolCall({
			name: 'create_doctype',
			status: 'ok',
			result: envelope({ doctype_id: '_06h.TodoMember', schema_version: 1 })
		});
		expect(display.label).toBe(m.assistant_tool_create_doctype());
		expect(display.context).toBe('Todo Member');
	});

	it('labels a builder page navigation from the result page', () => {
		const display = describeToolCall({
			name: 'go_to_page',
			status: 'ok',
			result: envelope({ navigated: true, page: 'doctype' })
		});
		expect(display.label).toBe(m.assistant_tool_go_to_page());
		expect(display.context).toBe(m.assistant_tool_page_doctype());
	});

	it('labels a workspace navigation from the result target', () => {
		const display = describeToolCall({
			name: 'navigate',
			status: 'ok',
			result: envelope({
				navigated: true,
				target: 'document',
				domain: 'crm',
				doctype: 'Customer',
				id: 'CUST-1'
			})
		});
		expect(display.label).toBe(m.assistant_tool_get_document());
		expect(display.context).toBe('Customer CUST-1');
		expect(display.icon).toBe('compass');
	});

	it('counts list results for the muted context', () => {
		const display = describeToolCall({
			name: 'list_domains',
			status: 'ok',
			result: envelope({ domains: [{ name: 'crm' }, { name: 'core' }] })
		});
		expect(display.label).toBe(m.assistant_tool_list_domains());
		expect(display.context).toBe(m.assistant_tool_count_plural({ count: 2 }));
	});
});

describe('describeToolCall — diagnostics', () => {
	it('reports a check_domain issue count as a warning', () => {
		const display = describeToolCall({
			name: 'check_domain',
			status: 'ok',
			result: envelope({
				domain: '_draft',
				domain_issues: [],
				doctypes: [{ doctype_id: '_draft.Todo', issue_count: 1, issues: [{}], notices: [] }]
			})
		});
		expect(display.label).toBe(m.assistant_tool_check_domain());
		expect(display.context).toBe(m.assistant_tool_check_found_issues());
		expect(display.statusLabel).toBe(m.assistant_tool_issue_singular({ count: 1 }));
		expect(display.tone).toBe('warn');
		expect(display.icon).toBe('shield');
	});

	it('adds domain-level and per-doctype issues together', () => {
		const display = describeToolCall({
			name: 'check_domain',
			status: 'ok',
			result: envelope({
				domain_issues: [{}],
				doctypes: [{ doctype_id: 'a', issue_count: 2 }]
			})
		});
		expect(display.statusLabel).toBe(m.assistant_tool_issue_plural({ count: 3 }));
	});

	it('shows the clean wording when a check_domain has no issues', () => {
		const display = describeToolCall({
			name: 'check_domain',
			status: 'ok',
			result: envelope({ domain_issues: [], doctypes: [] })
		});
		expect(display.context).toBe(m.assistant_tool_check_clean());
		expect(display.statusLabel).toBe(m.assistant_tool_ok());
		expect(display.tone).toBe('ok');
	});

	it('counts check_doctype issues from the issues array', () => {
		const display = describeToolCall({
			name: 'check_doctype',
			status: 'ok',
			result: envelope({ doctype_id: '_draft.Todo', issues: [{}, {}] })
		});
		expect(display.statusLabel).toBe(m.assistant_tool_issue_plural({ count: 2 }));
		expect(display.tone).toBe('warn');
	});
});

describe('describeToolCall — fallbacks and status', () => {
	it('uses a working label and status while running', () => {
		const display = describeToolCall({
			name: 'list_documents',
			status: 'running'
		});
		expect(display.label).toBe(m.assistant_tool_working());
		expect(display.statusLabel).toBe(m.assistant_tool_running());
		expect(display.tone).toBe('running');
		expect(display.context).toBeUndefined();
	});

	it('keeps the tool label and marks an error as failed', () => {
		const display = describeToolCall({
			name: 'update_doctype',
			status: 'error',
			result: JSON.stringify({ ok: false, error: 'validation failed' })
		});
		expect(display.label).toBe(m.assistant_tool_update_doctype());
		expect(display.statusLabel).toBe(m.assistant_tool_error());
		expect(display.tone).toBe('danger');
	});

	it('falls back to a humanized tool name for an unknown tool', () => {
		const display = describeToolCall({ name: 'inspect_domain', status: 'ok' });
		expect(display.label).toBe(m.assistant_tool_fallback({ tool: 'Inspect domain' }));
		expect(display.icon).toBe('wrench');
	});

	it('still renders a human label when the result is not JSON', () => {
		const display = describeToolCall({
			name: 'list_documents',
			status: 'ok',
			result: '3 rows'
		});
		expect(display.label).toBe(m.assistant_tool_list_documents());
		expect(display.context).toBeUndefined();
		expect(display.statusLabel).toBe(m.assistant_tool_ok());
	});
});

describe('iconForTool and humanizeIdentifier', () => {
	it('maps tool families to icons and keeps the wrench fallback', () => {
		expect(iconForTool('create_document')).toBe('plus');
		expect(iconForTool('delete_document_view')).toBe('trash');
		expect(iconForTool('search_documents')).toBe('search');
		expect(iconForTool('unknown_tool')).toBe('wrench');
	});

	it('turns doctype identifiers into readable words', () => {
		expect(humanizeIdentifier('_06h.TodoMember')).toBe('Todo Member');
		expect(humanizeIdentifier('todo_item')).toBe('Todo item');
		expect(humanizeIdentifier('Todo')).toBe('Todo');
		expect(humanizeIdentifier(undefined)).toBeUndefined();
	});
});
