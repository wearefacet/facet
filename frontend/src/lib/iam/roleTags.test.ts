// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import {
	defaultVisibleTags,
	effectiveTagsForDoctype,
	isWildcardVisibility,
	mergeTagMaps,
	normalizeVisibleTags,
	sortedTagMap,
	tagEntryExists,
	tagKeyMatches,
	tagMapsEqual,
	tagUnionOverflowForKey,
	TAG_DEFAULT,
	TAG_WILDCARD
} from './roleTags.js';

describe('normalizeVisibleTags', () => {
	it('returns the fail-closed default for missing values', () => {
		expect(normalizeVisibleTags(undefined)).toEqual({ '*.*': ['default'] });
		expect(normalizeVisibleTags(null)).toEqual({ '*.*': ['default'] });
		expect(normalizeVisibleTags(42)).toEqual({ '*.*': ['default'] });
		expect(defaultVisibleTags()).toEqual({ '*.*': ['default'] });
		expect(TAG_DEFAULT).toBe('default');
	});

	it('wraps the legacy array form as the *.* entry', () => {
		expect(normalizeVisibleTags(['default', 'hr'])).toEqual({ '*.*': ['default', 'hr'] });
		// Non-string entries drop.
		expect(normalizeVisibleTags(['a', 3, null])).toEqual({ '*.*': ['a'] });
	});

	it('keeps a canonical map and drops malformed entries', () => {
		expect(
			normalizeVisibleTags({ '*.*': ['default'], 'hr.Employee': ['salary'], 'bad.key.x': 'no' })
		).toEqual({ '*.*': ['default'], 'hr.Employee': ['salary'] });
		// Empty arrays drop; an emptied map falls back to the default.
		expect(normalizeVisibleTags({ '*.*': [], 'hr.Employee': [] })).toEqual({ '*.*': ['default'] });
	});
});

describe('tagKeyMatches', () => {
	it('matches the wildcard key against everything', () => {
		expect(tagKeyMatches('*.*', 'hr', ['Employee'])).toBe(true);
		expect(tagKeyMatches('*.*', 'crm', ['Deal', 'Note'])).toBe(true);
	});

	it('matches a domain wildcard only inside the domain', () => {
		expect(tagKeyMatches('crm.*', 'crm', ['Deal'])).toBe(true);
		expect(tagKeyMatches('crm.*', 'crm', ['Deal', 'Note'])).toBe(true);
		expect(tagKeyMatches('crm.*', 'hr', ['Employee'])).toBe(false);
	});

	it('prefix-matches concrete keys like the `on` grammar', () => {
		expect(tagKeyMatches('crm.Deal', 'crm', ['Deal'])).toBe(true);
		expect(tagKeyMatches('crm.Deal', 'crm', ['Deal', 'Note'])).toBe(true);
		expect(tagKeyMatches('crm.Deal.Note', 'crm', ['Deal', 'Note'])).toBe(true);
		expect(tagKeyMatches('crm.Deal', 'crm', ['Deal', 'Note'])).toBe(true);
		// A longer key does not match a shorter path.
		expect(tagKeyMatches('crm.Deal.Note', 'crm', ['Deal'])).toBe(false);
		// Segment mismatches.
		expect(tagKeyMatches('crm.Contact', 'crm', ['Deal'])).toBe(false);
	});

	it('rejects malformed keys', () => {
		expect(tagKeyMatches('hr', 'hr', ['Employee'])).toBe(false);
		expect(tagKeyMatches('*', 'hr', ['Employee'])).toBe(false);
	});
});

describe('effectiveTagsForDoctype', () => {
	const tags = {
		'*.*': ['default'],
		'hr.*': ['hrwide'],
		'hr.Employee': ['salary', 'personal'],
		'hr.Employee.Payroll': ['pay']
	};

	it('unions every matching entry', () => {
		expect(effectiveTagsForDoctype(tags, 'hr.Employee')).toEqual([
			'default',
			'hrwide',
			'salary',
			'personal'
		]);
		expect(effectiveTagsForDoctype(tags, 'hr.Employee.Payroll')).toEqual([
			'default',
			'hrwide',
			'salary',
			'personal',
			'pay'
		]);
	});

	it('unions only the baseline for doctypes without specific entries', () => {
		expect(effectiveTagsForDoctype(tags, 'crm.Deal')).toEqual(['default']);
	});

	it('returns nothing for a malformed qualified path', () => {
		expect(effectiveTagsForDoctype(tags, 'nodefault')).toEqual([]);
	});
});

describe('mergeTagMaps', () => {
	it('unions tags per key, first-seen order', () => {
		expect(
			mergeTagMaps([{ '*.*': ['default'] }, { '*.*': ['finance'], 'crm.Deal': ['own'] }])
		).toEqual({ '*.*': ['default', 'finance'], 'crm.Deal': ['own'] });
	});

	it('returns an empty map for no input', () => {
		expect(mergeTagMaps([])).toEqual({});
	});
});

describe('tagMapsEqual / sortedTagMap', () => {
	it('compares order-free', () => {
		expect(tagMapsEqual({ '*.*': ['a', 'b'] }, { '*.*': ['b', 'a'] })).toBe(true);
		expect(tagMapsEqual({ '*.*': ['a'] }, { '*.*': ['a', 'b'] })).toBe(false);
		expect(tagMapsEqual({ '*.*': ['a'] }, {})).toBe(false);
		expect(tagMapsEqual({}, {})).toBe(true);
	});

	it('sorts keys and tags', () => {
		expect(sortedTagMap({ 'b.B': ['z', 'a'], 'a.A': ['m'] })).toEqual({
			'a.A': ['m'],
			'b.B': ['a', 'z']
		});
	});
});

describe('isWildcardVisibility / tagEntryExists', () => {
	it('detects the wildcard tag on the baseline entry', () => {
		expect(isWildcardVisibility({ '*.*': ['*'] })).toBe(true);
		expect(isWildcardVisibility({ '*.*': ['default'] })).toBe(false);
		expect(isWildcardVisibility({})).toBe(false);
		expect(TAG_WILDCARD).toBe('*');
	});

	it('detects concrete entries for a doctype (show-granted filter)', () => {
		const tags = { '*.*': ['default'], 'crm.*': ['finance'] };
		expect(tagEntryExists(tags, 'crm.Deal')).toBe(true);
		expect(tagEntryExists(tags, 'hr.Employee')).toBe(false);
		// The baseline entry alone does not count.
		expect(tagEntryExists({ '*.*': ['default'] }, 'hr.Employee')).toBe(false);
	});
});

describe('tagUnionOverflowForKey', () => {
	it('accepts tags covered by a baseline entry with the same key', () => {
		const base = { 'hr.Employee': ['default', 'hr'] };
		expect(tagUnionOverflowForKey('hr.Employee', ['default', 'hr'], [base])).toEqual([]);
	});

	it('accepts tags covered by a prefix-matching baseline entry', () => {
		// A caller entry on `*.*` or `crm.*` covers `crm.Deal`.
		expect(tagUnionOverflowForKey('crm.Deal', ['finance'], [{ '*.*': ['finance'] }])).toEqual([]);
		expect(tagUnionOverflowForKey('crm.Deal', ['finance'], [{ 'crm.*': ['finance'] }])).toEqual([]);
	});

	it('accepts tags the committed map already carries (previous ∪ caller rule)', () => {
		const caller = { '*.*': ['default'] };
		const committed = { 'hr.Employee': ['pay'] };
		expect(tagUnionOverflowForKey('hr.Employee', ['pay'], [caller, committed])).toEqual([]);
	});

	it('contains everything under the wildcard tag', () => {
		expect(tagUnionOverflowForKey('crm.Deal', ['pay'], [{ '*.*': ['*'] }])).toEqual([]);
	});

	it('names tags outside both baselines', () => {
		const caller = { '*.*': ['default'] };
		expect(tagUnionOverflowForKey('hr.Employee', ['finance'], [caller])).toEqual(['finance']);
	});

	it('defers to the backend when the caller tags are unknown', () => {
		expect(tagUnionOverflowForKey('hr.Employee', ['finance'], [null])).toEqual([]);
		expect(tagUnionOverflowForKey('hr.Employee', ['finance'], [])).toEqual([]);
	});

	it('flags every tag on a malformed key', () => {
		expect(tagUnionOverflowForKey('nodefault', ['finance'], [{ '*.*': ['default'] }])).toEqual([
			'finance'
		]);
	});
});
