// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import { rowMatchesFilters } from './filterMatch.js';

/**
 * Unit tests for the grid's client-side filter matcher — the "hidden by
 * filter" dim on a created row that the active filter excludes.
 */

describe('rowMatchesFilters', () => {
	it('matches everything without filters or with empty values', () => {
		const row = { status: 'open' };
		expect(rowMatchesFilters(row, undefined)).toBe(true);
		expect(rowMatchesFilters(row, {})).toBe(true);
		expect(rowMatchesFilters(row, { status__eq: '' })).toBe(true);
		expect(rowMatchesFilters(row, { status__eq: null })).toBe(true);
	});

	it('a bare key is eq', () => {
		const row = { status: 'open' };
		expect(rowMatchesFilters(row, { status: 'open' })).toBe(true);
		expect(rowMatchesFilters(row, { status: 'closed' })).toBe(false);
	});

	it('eq and ne compare exact values', () => {
		const row = { status: 'open', n: 3 };
		expect(rowMatchesFilters(row, { status__eq: 'open' })).toBe(true);
		expect(rowMatchesFilters(row, { status__ne: 'closed' })).toBe(true);
		expect(rowMatchesFilters(row, { status__ne: 'open' })).toBe(false);
		expect(rowMatchesFilters(row, { n__eq: 3 })).toBe(true);
		expect(rowMatchesFilters(row, { n__eq: 4 })).toBe(false);
	});

	it('match and starts_with are case-insensitive text tests', () => {
		const row = { title: 'Déploiement Plateforme' };
		expect(rowMatchesFilters(row, { title__match: 'plateforme' })).toBe(true);
		expect(rowMatchesFilters(row, { title__match: 'absent' })).toBe(false);
		expect(rowMatchesFilters(row, { title__starts_with: 'déploiement' })).toBe(true);
		expect(rowMatchesFilters(row, { title__starts_with: 'plateforme' })).toBe(false);
	});

	it('the comparison operators order numerically and lexically', () => {
		const row = { n: 5, day: '2026-03-15' };
		expect(rowMatchesFilters(row, { n__gte: 5 })).toBe(true);
		expect(rowMatchesFilters(row, { n__gt: 5 })).toBe(false);
		expect(rowMatchesFilters(row, { n__lt: 6 })).toBe(true);
		expect(rowMatchesFilters(row, { n__lte: 4 })).toBe(false);
		expect(rowMatchesFilters(row, { day__gte: '2026-01-01' })).toBe(true);
		expect(rowMatchesFilters(row, { day__lt: '2026-03-15' })).toBe(false);
	});

	it('between takes the inclusive two-value bounds', () => {
		const row = { n: 5 };
		expect(rowMatchesFilters(row, { n__between: [1, 10] })).toBe(true);
		expect(rowMatchesFilters(row, { n__between: [5, 10] })).toBe(true);
		expect(rowMatchesFilters(row, { n__between: [6, 10] })).toBe(false);
	});

	it('in answers membership', () => {
		const row = { status: 'open' };
		expect(rowMatchesFilters(row, { status__in: ['open', 'hold'] })).toBe(true);
		expect(rowMatchesFilters(row, { status__in: ['closed'] })).toBe(false);
	});

	it('in matches a reference by the bare id tail of the stored token', () => {
		const row = { company: 'crm.Company.01ABC' };
		expect(rowMatchesFilters(row, { company__in: ['01ABC', '01DEF'] })).toBe(true);
		expect(rowMatchesFilters(row, { company__in: ['crm.Company.01ABC'] })).toBe(true);
		expect(rowMatchesFilters(row, { company__in: ['01XYZ'] })).toBe(false);
		expect(rowMatchesFilters(row, { company__in: [] })).toBe(false);
	});

	it('money compares on the amount pair', () => {
		const row = { value: { value: '45000', currency: 'EUR' } };
		expect(rowMatchesFilters(row, { value__gte: 40000 })).toBe(true);
		expect(rowMatchesFilters(row, { value__lt: 40000 })).toBe(false);
		expect(rowMatchesFilters(row, { value__eq: { value: '45000', currency: 'EUR' } })).toBe(true);
		expect(rowMatchesFilters(row, { value__eq: { value: '45000', currency: 'USD' } })).toBe(false);
	});

	it('the search key and unknown fields never dim', () => {
		const row = { status: 'open' };
		expect(rowMatchesFilters(row, { search: 'anything' })).toBe(true);
		expect(rowMatchesFilters(row, { ghost__eq: 'x' })).toBe(true);
	});

	it('an unknown operator matches (no dim over a wrong dim)', () => {
		const row = { value: { value: '45000', currency: 'EUR' } };
		expect(rowMatchesFilters(row, { value__currency: 'EUR' })).toBe(true);
	});

	it('one failing filter fails the row', () => {
		const row = { status: 'open', n: 1 };
		expect(rowMatchesFilters(row, { status__eq: 'open', n__gte: 5 })).toBe(false);
	});
});
