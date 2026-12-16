// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import {
	budgetInputToValue,
	budgetInputValid,
	budgetPerDay,
	budgetPerDayHint,
	budgetToInput,
	compactTokenCount,
	parseBudgetInput
} from './roleBudget.js';

describe('budgetPerDay', () => {
	it('divides the 30-day budget into an average per day', () => {
		expect(budgetPerDay(500000)).toBe(16667);
		expect(budgetPerDay(0)).toBe(0);
	});

	it('rounds to whole tokens', () => {
		expect(budgetPerDay(45)).toBe(2);
		expect(budgetPerDay(44)).toBe(1);
	});
});

describe('budgetPerDayHint', () => {
	it('renders the daily average in compact notation', () => {
		expect(budgetPerDayHint('500000')).toBe('16.7k');
		expect(budgetPerDayHint('50b')).toBe('1.7b');
		expect(budgetPerDayHint('16.7k')).toBe('557');
		expect(budgetPerDayHint('0')).toBe('0');
	});

	it('hides the hint when the input does not parse', () => {
		expect(budgetPerDayHint('')).toBeNull();
		expect(budgetPerDayHint('abc')).toBeNull();
		expect(budgetPerDayHint('1.2345k')).toBeNull();
	});
});

describe('compactTokenCount', () => {
	it('keeps values under a thousand plain', () => {
		expect(compactTokenCount(0)).toBe('0');
		expect(compactTokenCount(742)).toBe('742');
		expect(compactTokenCount(999)).toBe('999');
	});

	it('abbreviates thousands, millions, and billions as k/m/b', () => {
		expect(compactTokenCount(1000)).toBe('1k');
		expect(compactTokenCount(1500)).toBe('1.5k');
		expect(compactTokenCount(16667)).toBe('16.7k');
		expect(compactTokenCount(1_000_000)).toBe('1m');
		expect(compactTokenCount(2_500_000)).toBe('2.5m');
		expect(compactTokenCount(1_000_000_000)).toBe('1b');
	});

	it('rounds to one decimal and trims the trailing zero', () => {
		expect(compactTokenCount(10_000)).toBe('10k');
		expect(compactTokenCount(123_456)).toBe('123.5k');
	});

	it('moves a round-up into the next unit at the boundary', () => {
		expect(compactTokenCount(999_950)).toBe('1m');
		expect(compactTokenCount(999_950_000)).toBe('1b');
	});

	it('falls back to the plain integer past the largest unit', () => {
		expect(compactTokenCount(1_000_000_000_000)).toBe('1000000000000');
	});
});

describe('budgetToInput', () => {
	it('maps null and undefined to the empty string', () => {
		expect(budgetToInput(null)).toBe('');
		expect(budgetToInput(undefined)).toBe('');
	});

	it('formats a set budget as its decimal string', () => {
		expect(budgetToInput(500000)).toBe('500000');
		expect(budgetToInput(0)).toBe('0');
	});
});

describe('budgetInputValid', () => {
	it('accepts any input while Unlimited is checked', () => {
		expect(budgetInputValid(true, '')).toBe(true);
		expect(budgetInputValid(true, 'abc')).toBe(true);
	});

	it('accepts digits (with surrounding blanks) when unchecked', () => {
		expect(budgetInputValid(false, '500000')).toBe(true);
		expect(budgetInputValid(false, ' 42 ')).toBe(true);
	});

	it('accepts the compact k/m/b shorthand when unchecked', () => {
		expect(budgetInputValid(false, '5m')).toBe(true);
		expect(budgetInputValid(false, '5M')).toBe(true);
		expect(budgetInputValid(false, '16.7k')).toBe(true);
	});

	it('rejects an empty input when unchecked', () => {
		expect(budgetInputValid(false, '')).toBe(false);
		expect(budgetInputValid(false, '   ')).toBe(false);
	});

	it('rejects negative, fractional, and non-digit input when unchecked', () => {
		expect(budgetInputValid(false, '-5')).toBe(false);
		expect(budgetInputValid(false, '12.5')).toBe(false);
		expect(budgetInputValid(false, '1e3')).toBe(false);
		expect(budgetInputValid(false, '12a')).toBe(false);
	});
});

describe('parseBudgetInput', () => {
	it('parses the exact integer form', () => {
		expect(parseBudgetInput('500000')).toBe(500000);
		expect(parseBudgetInput(' 42 ')).toBe(42);
		expect(parseBudgetInput('0')).toBe(0);
	});

	it('expands the compact shorthand, case-insensitive', () => {
		expect(parseBudgetInput('5k')).toBe(5000);
		expect(parseBudgetInput('5K')).toBe(5000);
		expect(parseBudgetInput('5m')).toBe(5_000_000);
		expect(parseBudgetInput('5M')).toBe(5_000_000);
		expect(parseBudgetInput('5b')).toBe(5_000_000_000);
		expect(parseBudgetInput(' 1.5k ')).toBe(1500);
	});

	it('expands a decimal fraction against the unit scale', () => {
		expect(parseBudgetInput('16.7k')).toBe(16700);
		expect(parseBudgetInput('0.5m')).toBe(500000);
		expect(parseBudgetInput('5.00k')).toBe(5000);
	});

	it('rejects a fraction that does not land on whole tokens', () => {
		expect(parseBudgetInput('1.2345k')).toBeNull();
		expect(parseBudgetInput('12.5')).toBeNull();
		expect(parseBudgetInput('5.')).toBeNull();
		expect(parseBudgetInput('.5k')).toBeNull();
	});

	it('rejects malformed input', () => {
		expect(parseBudgetInput('')).toBeNull();
		expect(parseBudgetInput('-5')).toBeNull();
		expect(parseBudgetInput('1e3')).toBeNull();
		expect(parseBudgetInput('12a')).toBeNull();
		expect(parseBudgetInput('5 m')).toBeNull();
	});
});

describe('budgetInputToValue', () => {
	it('maps a checked Unlimited box to an explicit null', () => {
		expect(budgetInputToValue(true, '')).toBeNull();
		expect(budgetInputToValue(true, '500')).toBeNull();
	});

	it('maps an unchecked valid input to its number', () => {
		expect(budgetInputToValue(false, '500000')).toBe(500000);
		expect(budgetInputToValue(false, ' 42 ')).toBe(42);
		expect(budgetInputToValue(false, '0')).toBe(0);
	});

	it('expands the compact shorthand to its stored value', () => {
		expect(budgetInputToValue(false, '5M')).toBe(5_000_000);
		expect(budgetInputToValue(false, '16.7k')).toBe(16700);
	});

	it('maps an unchecked invalid input to null (callers must validate first)', () => {
		expect(budgetInputToValue(false, '')).toBeNull();
		expect(budgetInputToValue(false, '-5')).toBeNull();
	});

	it('round-trips a set budget through the input and back', () => {
		const budget = 750000;
		expect(budgetInputToValue(false, budgetToInput(budget))).toBe(budget);
	});
});
