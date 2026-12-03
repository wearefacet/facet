// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import {
	composeHooks,
	cronShapeError,
	defaultHookScript,
	hookRowsFromList,
	hookSourceLabel,
	missingExportError,
	newHookRow,
	requiredExport,
	type DomainHook,
	type HookRow
} from './domainHooks.js';

const EVENT_SCRIPT = 'local export = {}\n\nfunction export.on_event(ctx)\nend\n\nreturn export';
const SCHEDULE_SCRIPT =
	'local export = {}\n\nfunction export.on_schedule(ctx)\nend\n\nreturn export';

describe('hookRowsFromList', () => {
	it('returns no rows for a missing or empty array', () => {
		expect(hookRowsFromList(undefined)).toEqual([]);
		expect(hookRowsFromList([])).toEqual([]);
	});

	it('builds one flat row per stored hook', () => {
		const stored: DomainHook[] = [
			{
				id: 'notify-credit',
				kind: 'event',
				script: EVENT_SCRIPT,
				source: { domain: 'accountancy', doc_type: 'Contract', events: ['created'] }
			},
			{ id: 'nightly-rollup', kind: 'schedule', script: SCHEDULE_SCRIPT, schedule: '0 3 * * *' }
		];
		expect(hookRowsFromList(stored)).toEqual([
			{
				id: 'notify-credit',
				kind: 'event',
				script: EVENT_SCRIPT,
				sourceDomain: 'accountancy',
				sourceDocType: 'Contract',
				sourceEvents: ['created'],
				schedule: ''
			},
			{
				id: 'nightly-rollup',
				kind: 'schedule',
				script: SCHEDULE_SCRIPT,
				sourceDomain: '',
				sourceDocType: '',
				sourceEvents: [],
				schedule: '0 3 * * *'
			}
		]);
	});

	it('defaults every hole so the row stays editable without null-checks', () => {
		const rows = hookRowsFromList([{ id: 'h', kind: 'event', script: 'x' } as DomainHook]);
		expect(rows[0]).toEqual({
			id: 'h',
			kind: 'event',
			script: 'x',
			sourceDomain: '',
			sourceDocType: '',
			sourceEvents: [],
			schedule: ''
		});
	});

	it('maps an unknown kind to event (the registry fail-closed stance)', () => {
		const rows = hookRowsFromList([
			{ id: 'h', kind: 'weird', script: 'x' } as unknown as DomainHook
		]);
		expect(rows[0]?.kind).toBe('event');
	});
});

describe('composeHooks', () => {
	it('round-trips the canonical event and schedule shapes', () => {
		const stored: DomainHook[] = [
			{ id: 'a', kind: 'event', script: EVENT_SCRIPT, source: { domain: 'crm' } },
			{ id: 'b', kind: 'schedule', script: SCHEDULE_SCRIPT, schedule: '*/5 * * * *' }
		];
		expect(composeHooks(hookRowsFromList(stored))).toEqual(stored);
	});

	it('omits doc_type and events when empty (omitted = all events)', () => {
		const rows: HookRow[] = [
			{
				id: 'a',
				kind: 'event',
				script: EVENT_SCRIPT,
				sourceDomain: 'crm',
				sourceDocType: '',
				sourceEvents: [],
				schedule: ''
			}
		];
		expect(composeHooks(rows)).toEqual([
			{ id: 'a', kind: 'event', script: EVENT_SCRIPT, source: { domain: 'crm' } }
		]);
	});

	it('keeps a filled source and copies the events array', () => {
		const rows: HookRow[] = [
			{
				id: 'a',
				kind: 'event',
				script: EVENT_SCRIPT,
				sourceDomain: 'crm',
				sourceDocType: 'Deal',
				sourceEvents: ['created', 'updated'],
				schedule: ''
			}
		];
		const out = composeHooks(rows);
		expect(out[0]?.source).toEqual({
			domain: 'crm',
			doc_type: 'Deal',
			events: ['created', 'updated']
		});
		// The compose copies — mutating the row afterwards cannot leak in.
		rows[0]!.sourceEvents.push('deleted');
		expect(out[0]?.source?.events).toEqual(['created', 'updated']);
	});

	it('emits the schedule key for schedule hooks and drops the source fields', () => {
		const rows: HookRow[] = [
			{
				id: 'b',
				kind: 'schedule',
				script: SCHEDULE_SCRIPT,
				sourceDomain: 'crm',
				sourceDocType: 'Deal',
				sourceEvents: ['created'],
				schedule: '0 3 * * *'
			}
		];
		expect(composeHooks(rows)).toEqual([
			{ id: 'b', kind: 'schedule', script: SCHEDULE_SCRIPT, schedule: '0 3 * * *' }
		]);
	});

	it('returns an empty array for no rows', () => {
		expect(composeHooks([])).toEqual([]);
	});
});

describe('newHookRow', () => {
	it('allocates a unique id and seeds the event starter script', () => {
		const row = newHookRow([]);
		expect(row.id).toBe('hook');
		expect(row.kind).toBe('event');
		expect(row.script).toBe(defaultHookScript('event'));
		expect(defaultHookScript('event')).toContain('on_event');
	});

	it('collides against the existing ids', () => {
		const existing = hookRowsFromList([{ id: 'hook', kind: 'event', script: '' }]);
		expect(newHookRow(existing).id).toBe('hook_1');
	});
});

describe('requiredExport', () => {
	it('names the export per kind', () => {
		expect(requiredExport('event')).toBe('on_event');
		expect(requiredExport('schedule')).toBe('on_schedule');
	});
});

describe('missingExportError', () => {
	it('accepts a script that exports the required function', () => {
		expect(missingExportError({ kind: 'event', script: EVENT_SCRIPT })).toBeUndefined();
		expect(missingExportError({ kind: 'schedule', script: SCHEDULE_SCRIPT })).toBeUndefined();
	});

	it('flags the wrong export for the kind', () => {
		const err = missingExportError({ kind: 'schedule', script: EVENT_SCRIPT });
		expect(err).toBeTruthy();
		expect(err).toContain('on_schedule');
	});

	it('stays silent for an unparsed or export-less script (backend owns those)', () => {
		expect(missingExportError({ kind: 'event', script: 'not lua (((' })).toBeUndefined();
		expect(missingExportError({ kind: 'event', script: '' })).toBeUndefined();
		expect(missingExportError({ kind: 'event', script: 'return {}' })).toBeUndefined();
	});
});

describe('cronShapeError', () => {
	it('accepts the supported forms', () => {
		expect(cronShapeError('0 3 * * *')).toBeUndefined();
		expect(cronShapeError('*/5 * * * *')).toBeUndefined();
		expect(cronShapeError('0 0 1 1 *')).toBeUndefined();
		expect(cronShapeError('0 9-17/2 * * 1,3,5')).toBeUndefined();
	});

	it('rejects the wrong field count', () => {
		expect(cronShapeError('0 3 * *')).toBeTruthy();
		expect(cronShapeError('0 3 * * * *')).toBeTruthy();
	});

	it('rejects macros and modifiers', () => {
		expect(cronShapeError('@hourly')).toBeTruthy();
		expect(cronShapeError('0 3 * * L')).toBeTruthy();
	});

	it('stays silent for an empty value (the backend required-field check owns it)', () => {
		expect(cronShapeError('')).toBeUndefined();
		expect(cronShapeError('   ')).toBeUndefined();
	});
});

describe('hookSourceLabel', () => {
	it('joins the doctype when set', () => {
		expect(hookSourceLabel({ sourceDomain: 'crm', sourceDocType: 'Deal' })).toBe('crm.Deal');
		expect(hookSourceLabel({ sourceDomain: 'crm', sourceDocType: '' })).toBe('crm');
	});

	it('falls back to a dash without a domain', () => {
		expect(hookSourceLabel({ sourceDomain: '', sourceDocType: 'Deal' })).toBe('—');
	});
});
