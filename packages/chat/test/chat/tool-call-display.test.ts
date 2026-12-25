// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { englishMessages } from '../../src/index.js';
import { describeToolCall, iconForTool } from '../../src/chat/tool-call-display.js';

const m = englishMessages;

describe('describeToolCall', () => {
	it('describes a running call', () => {
		const d = describeToolCall({ name: 'list_documents', status: 'running' }, m);
		expect(d.label).toBe('Action in progress…');
		expect(d.statusLabel).toBe('Working…');
		expect(d.tone).toBe('running');
		expect(d.icon).toBe('list');
	});

	it('describes a successful list with a result count', () => {
		const result = JSON.stringify({
			ok: true,
			data: { data: [{ id: 'a' }, { id: 'b' }], meta: { total: 2 } }
		});
		const d = describeToolCall({ name: 'list_documents', result, status: 'ok' }, m);
		expect(d.label).toBe('Listed documents');
		expect(d.context).toBe('2 results');
		expect(d.statusLabel).toBe('Done');
		expect(d.tone).toBe('ok');
	});

	it('describes a failed call', () => {
		const d = describeToolCall({ name: 'get_document', status: 'error' }, m);
		expect(d.statusLabel).toBe('Failed');
		expect(d.tone).toBe('danger');
	});

	it('flags a check tool with issues as a warning', () => {
		const result = JSON.stringify({
			ok: true,
			data: { data: { issues: [{ severity: 'warning' }] }, meta: {} }
		});
		const d = describeToolCall({ name: 'check_doctype', result, status: 'ok' }, m);
		expect(d.tone).toBe('warn');
		expect(d.statusLabel).toBe('1 issue');
		expect(d.context).toBe('found something to fix');
	});

	it('falls back to a humanized tool name for an unknown tool', () => {
		const d = describeToolCall({ name: 'some_new_tool', status: 'ok' }, m);
		expect(d.label).toBe('Used Some new tool');
		expect(d.icon).toBe('wrench');
	});
});

describe('iconForTool', () => {
	it('maps known tools and defaults to the wrench', () => {
		expect(iconForTool('create_document')).toBe('plus');
		expect(iconForTool('search_documents')).toBe('search');
		expect(iconForTool('unknown')).toBe('wrench');
	});
});
