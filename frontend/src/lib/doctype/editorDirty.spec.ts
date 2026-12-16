// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { doctypeEditorDirty, normalizeWorkingCopy } from './editorDirty.js';
import { parseDoctypeDef } from './types.js';

// The editor seeds its working copy from the raw record, then normalizes the
// optional strings. These helpers mirror that seed so each example starts from
// the exact state the component holds on mount.
function seed(raw: Record<string, unknown>) {
	return normalizeWorkingCopy(parseDoctypeDef(structuredClone(raw)));
}

const rawDeal = {
	doctype: 'Deal',
	domain: 'crm',
	label: 'Deal',
	fields: {
		title: { type: 'string', required: true },
		value: { type: 'money' }
	},
	children: {},
	actions: {}
};

describe('doctypeEditorDirty', () => {
	it('is clean when the working copy matches the seeded record', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(false);
	});

	it('is dirty after a field is added', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		def.fields.push({ key: 'new_field', type: 'string' });
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(true);
	});

	it('is dirty after a field key is renamed', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		def.fields[0] = { ...def.fields[0], key: 'headline' };
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(true);
	});

	it('is dirty after a field property changes', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		def.fields[0] = { ...def.fields[0], title: 'Headline' };
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(true);
	});

	it('is clean when a change is normalized away', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		// The record carries no color; the editor coalesces it to ''. The
		// serializer drops the empty value, so the save body is unchanged.
		def.color = '';
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(false);
	});

	it('is clean when the record carries a display-name template', () => {
		const raw = { ...structuredClone(rawDeal), display_name: '$title' };
		const def = seed(raw);
		expect(doctypeEditorDirty(def, raw, '$title', '')).toBe(false);
	});

	it('is dirty after the display-name template changes', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		expect(doctypeEditorDirty(def, raw, '$title', '')).toBe(true);
	});

	it('is dirty after the search template changes', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		expect(doctypeEditorDirty(def, raw, '', '{{ title }}')).toBe(true);
	});

	it('is clean when the record stores an empty search and the input is empty', () => {
		const raw = { ...structuredClone(rawDeal), search: '' };
		const def = seed(raw);
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(false);
	});

	it('is clean when the record has no script and the editor holds the empty string', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		expect(def.script).toBe('');
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(false);
	});

	it('is dirty after the script changes', () => {
		const raw = structuredClone(rawDeal);
		const def = seed(raw);
		def.script = 'return 1';
		expect(doctypeEditorDirty(def, raw, '', '')).toBe(true);
	});
});
