// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import {
	mergeTemplates,
	diffPermissionLines,
	impliedBy,
	effectiveScopeOf,
	formatPermissionLine,
	templateDotColor,
	templateRemovalWrite,
	UNRESTRICTED,
	type TemplateContentLike
} from './roleTemplates.js';
import type { PermissionRaw } from './rbacModel.js';

// ── Shared merge fixtures ──────────────────────────────────────────────────
// The same fixture set the backend merge spec runs
// (`spec/fixtures/rbac/template_merge/`), read directly so the TS port and
// the Crystal original stay provably in step (`doc/backend/rbac.md` → Merge).

const FIXTURE_DIR = join(__dirname, '../../../../../../spec/fixtures/rbac/template_merge');

interface MergeFixture {
	name: string;
	description: string;
	templates: TemplateContentLike[];
	expected: {
		permissions: PermissionRaw[];
		visible_tags: Record<string, string[]>;
	};
}

const fixtureFiles = readdirSync(FIXTURE_DIR).filter((f) => f.endsWith('.json'));
expect(fixtureFiles.length).toBeGreaterThanOrEqual(6);

describe.each(fixtureFiles.map((f) => f.replace(/\.json$/, '')))('merge fixture %s', (name) => {
	const fixture = JSON.parse(
		readFileSync(join(FIXTURE_DIR, `${name}.json`), 'utf-8')
	) as MergeFixture;

	it(`merges like the backend: ${fixture.description}`, () => {
		const refs = fixture.templates.map((_, i) => `t${i}`);
		const merged = mergeTemplates(fixture.templates, refs);
		expect(merged.permissions).toEqual(fixture.expected.permissions);
		expect(merged.visible_tags).toEqual(fixture.expected.visible_tags);
	});
});

// ── mergeTemplates extras (origin tracking + malformed input) ─────────────

describe('mergeTemplates origins', () => {
	it('tracks which template contributed each scope', () => {
		const merged = mergeTemplates(
			[
				{ permissions: [{ action: 'read', on: 'crm.Deal', scope: ['$mine'] }], visible_tags: {} },
				{
					permissions: [{ action: 'read', on: 'crm.Deal', scope: ['$global'] }],
					visible_tags: {}
				}
			],
			['sales_rep', 'sales_manager']
		);
		// The folded line's scope union carries both origins.
		expect(merged.permissions).toEqual([
			{ action: 'read', on: 'crm.Deal', scope: ['$global', '$mine'] }
		]);
		expect(merged.lineOrigins['crm.Deal'].read).toEqual({
			$mine: ['sales_rep'],
			$global: ['sales_manager']
		});
	});

	it('lands an unrestricted contribution under the UNRESTRICTED key', () => {
		const merged = mergeTemplates(
			[{ permissions: [{ action: 'read', on: 'crm.Deal' }], visible_tags: {} }],
			['boss']
		);
		expect(merged.lineOrigins['crm.Deal'].read).toEqual({ [UNRESTRICTED]: ['boss'] });
	});

	it('tracks tag origins per key', () => {
		const merged = mergeTemplates(
			[
				{ permissions: [], visible_tags: { 'hr.Employee': ['salary'] } },
				{ permissions: [], visible_tags: { 'hr.Employee': ['personal'] } }
			],
			['a', 'b']
		);
		expect(merged.tagOrigins['hr.Employee']).toEqual({
			salary: ['a'],
			personal: ['b']
		});
	});

	it('skips a missing template without shifting the ref mapping', () => {
		const merged = mergeTemplates(
			[
				{ permissions: [{ action: 'read', on: 'crm.Deal' }], visible_tags: {} },
				undefined,
				{ permissions: [{ action: 'update', on: 'crm.Deal' }], visible_tags: {} }
			],
			['a', 'gone', 'c']
		);
		expect(merged.permissions).toEqual([
			{ action: 'read', on: 'crm.Deal' },
			{ action: 'update', on: 'crm.Deal' }
		]);
		expect(merged.lineOrigins['crm.Deal'].update).toEqual({ [UNRESTRICTED]: ['c'] });
	});

	it('drops malformed lines (missing action or on)', () => {
		const merged = mergeTemplates(
			[
				{
					permissions: [
						{ action: 'read', on: 'crm.Deal' },
						{ on: 'crm.Deal' },
						{ action: 'update' },
						'junk'
					] as unknown[],
					visible_tags: {}
				}
			],
			['a']
		);
		expect(merged.permissions).toEqual([{ action: 'read', on: 'crm.Deal' }]);
	});
});

// ── diffPermissionLines / impliedBy ────────────────────────────────────────

describe('diffPermissionLines', () => {
	const current: PermissionRaw[] = [
		{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
		{ action: 'update', on: 'crm.Deal', scope: ['$mine'] }
	];

	it('finds added and removed lines', () => {
		const proposed: PermissionRaw[] = [
			{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'delete', on: 'crm.Deal', scope: ['$mine'] }
		];
		const diff = diffPermissionLines(current, proposed);
		expect(diff.added).toEqual([{ action: 'delete', on: 'crm.Deal', scope: ['$mine'] }]);
		expect(diff.removed).toEqual([{ action: 'update', on: 'crm.Deal', scope: ['$mine'] }]);
	});

	it('reads a widened line as widened, not added (implication beats the key)', () => {
		const proposed: PermissionRaw[] = [
			...current,
			{ action: 'read', on: 'crm.Deal', scope: ['$mine', '$global'] }
		];
		// The widened read line is a NEW key (added) and not implied by the
		// narrower one (widened). The folded merge keeps it as its own line.
		const diff = diffPermissionLines(current, proposed);
		expect(diff.widened).toBe(1);
		expect(diff.added).toHaveLength(1);
	});

	it('does not read a narrowed line as widened', () => {
		const proposed: PermissionRaw[] = [{ action: 'read', on: 'crm.Deal', scope: ['$mine'] }];
		const diff = diffPermissionLines(current, proposed);
		expect(diff.widened).toBe(0);
		expect(diff.removed).toEqual([{ action: 'update', on: 'crm.Deal', scope: ['$mine'] }]);
	});

	it('treats a re-ordered scope list as unchanged', () => {
		const proposed: PermissionRaw[] = [
			{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'update', on: 'crm.Deal', scope: ['$mine'] }
		];
		const reordered: PermissionRaw[] = [
			{ action: 'update', on: 'crm.Deal', scope: ['$mine'] },
			{ action: 'read', on: 'crm.Deal', scope: ['$mine'] }
		];
		const diff = diffPermissionLines(reordered, proposed);
		expect(diff.added).toEqual([]);
		expect(diff.removed).toEqual([]);
		expect(diff.widened).toBe(0);
	});
});

describe('impliedBy', () => {
	it('an unrestricted holder implies any line with the same reach', () => {
		expect(
			impliedBy(
				{ action: 'read', on: 'crm.Deal', scope: ['$mine'] },
				{ action: 'read', on: 'crm.Deal' }
			)
		).toBe(true);
	});

	it('a scoped line implies nothing outside its reach', () => {
		expect(
			impliedBy(
				{ action: 'read', on: 'crm.Deal' },
				{ action: 'read', on: 'crm.Deal', scope: ['$mine'] }
			)
		).toBe(false);
	});

	it('respects the reach prefix rule', () => {
		// The only wildcard reach in the permission grammar is `*.*`; a `*`
		// path segment elsewhere is literal (mirrors `Permission#matches_path?`).
		expect(
			impliedBy({ action: 'read', on: 'crm.Deal.Comment' }, { action: 'read', on: 'crm.Deal' })
		).toBe(true);
		expect(
			impliedBy({ action: 'read', on: 'crm.Deal' }, { action: 'read', on: 'crm.Deal.Comment' })
		).toBe(false);
		expect(impliedBy({ action: 'read', on: 'crm.Deal' }, { action: 'read', on: 'hr.Deal' })).toBe(
			false
		);
	});

	it('respects the action rule', () => {
		expect(impliedBy({ action: 'read', on: 'crm.Deal' }, { action: '*', on: 'crm.Deal' })).toBe(
			true
		);
		expect(
			impliedBy({ action: 'read', on: 'crm.Deal' }, { action: 'update', on: 'crm.Deal' })
		).toBe(false);
	});

	it('a wildcard reach is contained only by a wildcard holder', () => {
		expect(impliedBy({ action: 'read', on: '*.*' }, { action: 'read', on: '*.*' })).toBe(true);
		expect(impliedBy({ action: 'read', on: '*.*' }, { action: 'read', on: 'crm.Deal' })).toBe(
			false
		);
		expect(impliedBy({ action: 'read', on: 'crm.Deal' }, { action: 'read', on: '*.*' })).toBe(true);
	});

	it('requires carve-outs to survive', () => {
		// A holder carve-out intersecting the line's reach must appear on the
		// line too; the wildcard reach touches every concrete entry.
		expect(
			impliedBy(
				{ action: 'read', on: 'crm.Deal' },
				{ action: 'read', on: '*.*', except: ['crm.Deal'] }
			)
		).toBe(false);
		expect(
			impliedBy(
				{ action: 'read', on: '*.*', except: ['crm.Deal'] },
				{ action: 'read', on: '*.*', except: ['crm.Deal'] }
			)
		).toBe(true);
		// A carve-out outside the line's reach never blocks.
		expect(
			impliedBy(
				{ action: 'read', on: 'hr.Employee' },
				{ action: 'read', on: 'hr.Employee', except: ['hr.Payroll'] }
			)
		).toBe(true);
	});
});

// ── Render / misc helpers ──────────────────────────────────────────────────

describe('effectiveScopeOf / formatPermissionLine', () => {
	it('collapses $all to unrestricted', () => {
		expect(effectiveScopeOf({ action: 'read', on: 'crm.Deal', scope: ['$all'] })).toEqual([]);
		expect(effectiveScopeOf({ action: 'read', on: 'crm.Deal' })).toEqual([]);
	});

	it('formats a line for the diff lists', () => {
		expect(formatPermissionLine({ action: 'read', on: 'crm.Deal' })).toBe('read crm.Deal — All');
		expect(
			formatPermissionLine({ action: 'read', on: 'crm.Deal', scope: ['$mine', '$global'] })
		).toBe('read crm.Deal — $global · $mine');
		expect(formatPermissionLine({ action: 'read', on: 'crm.*', except: ['crm.Deal'] })).toBe(
			'read crm.* — All except crm.Deal'
		);
	});
});

describe('templateDotColor', () => {
	it('assigns a stable palette colour per name', () => {
		expect(templateDotColor('sales_rep')).toBe(templateDotColor('sales_rep'));
		expect(templateDotColor('a')).not.toBe(templateDotColor('b'));
	});
});

// ── The delete resolution's remove write ─────────────────────────────────

describe('templateRemovalWrite', () => {
	it('keeps the remaining refs — the server re-merges from them', () => {
		expect(templateRemovalWrite(['sales_rep', 'sales_manager'], 'sales_rep')).toEqual({
			template_refs: ['sales_manager']
		});
	});

	it('drops only the removed name', () => {
		expect(templateRemovalWrite(['a', 'b', 'c'], 'b')).toEqual({ template_refs: ['a', 'c'] });
	});

	it('sends the empty merge as rights when the removed template was the only ref', () => {
		// The same shape the backend merge of zero templates lands
		// (`TemplateMerge.merge([])` — the fail-closed default tags).
		expect(templateRemovalWrite(['sales_rep'], 'sales_rep')).toEqual({
			permissions: [],
			visible_tags: { '*.*': ['default'] }
		});
		expect(templateRemovalWrite([], 'sales_rep')).toEqual({
			permissions: [],
			visible_tags: { '*.*': ['default'] }
		});
	});
});
