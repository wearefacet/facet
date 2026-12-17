// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import * as m from '$lib/paraglide/messages';
import type { DataDriver } from '$lib/datasource/driver.js';
import {
	actorFallbackLabel,
	isAccountId,
	isMachinePrincipal,
	resolveActorIdLabel
} from './actorLabel.js';

const ACCOUNT_ULID = '01HAAAAAAAAAAAAAAAAAAAAAAA';
const ACCOUNT_EMAIL = 'ada@company.com';

function driverFor(show: (id: string) => Promise<unknown>): {
	driver: DataDriver;
	shown: string[];
} {
	const shown: string[] = [];
	const driver = {
		domain: () => ({
			doctype: () => ({
				doc: (id: string) => ({
					show: () => {
						shown.push(id);
						return show(id);
					}
				})
			})
		})
	} as unknown as DataDriver;
	return { driver, shown };
}

describe('isAccountId', () => {
	it('accepts a human account email id', () => {
		expect(isAccountId(ACCOUNT_EMAIL)).toBe(true);
		expect(isAccountId('ada.lovelace@company.co.uk')).toBe(true);
	});

	it('accepts a service account ULID id', () => {
		expect(isAccountId(ACCOUNT_ULID)).toBe(true);
	});

	it('rejects machine principals and malformed ids', () => {
		expect(isAccountId('system')).toBe(false);
		expect(isAccountId('system:rollback')).toBe(false);
		expect(isAccountId('anonymous')).toBe(false);
		expect(isAccountId('account-1')).toBe(false);
		expect(isAccountId('ada@')).toBe(false);
		expect(isAccountId('@company.com')).toBe(false);
		expect(isAccountId('')).toBe(false);
	});
});

describe('isMachinePrincipal', () => {
	it('treats an account email id as an account', () => {
		expect(isMachinePrincipal(ACCOUNT_EMAIL)).toBe(false);
		expect(isMachinePrincipal(ACCOUNT_ULID)).toBe(false);
	});

	it('treats system principals as machine principals', () => {
		expect(isMachinePrincipal('system')).toBe(true);
		expect(isMachinePrincipal('system:migration')).toBe(true);
	});

	it('treats null and undefined as not a principal', () => {
		expect(isMachinePrincipal(null)).toBe(false);
		expect(isMachinePrincipal(undefined)).toBe(false);
	});
});

describe('actorFallbackLabel', () => {
	it('keeps an email actor id for background hydration', () => {
		expect(actorFallbackLabel(ACCOUNT_EMAIL)).toBe(ACCOUNT_EMAIL);
	});

	it('renders the localized System label for a machine principal', () => {
		expect(actorFallbackLabel('system')).toBe(m.common_system());
		expect(actorFallbackLabel('system:migration')).toBe(m.common_system());
	});

	it('returns null without an actor', () => {
		expect(actorFallbackLabel(null)).toBeNull();
	});
});

describe('resolveActorIdLabel', () => {
	it('resolves an email account id through one iam.Account show', async () => {
		const { driver, shown } = driverFor(async () => ({
			data: { email: ACCOUNT_EMAIL, name: 'Ada Lovelace' },
			meta: { display_name: 'Ada Lovelace' }
		}));
		await expect(resolveActorIdLabel(driver, ACCOUNT_EMAIL)).resolves.toBe('Ada Lovelace');
		expect(shown).toEqual([ACCOUNT_EMAIL]);
	});

	it('skips the show for a machine principal', async () => {
		const { driver, shown } = driverFor(async () => ({}));
		await expect(resolveActorIdLabel(driver, 'system')).resolves.toBe(m.common_system());
		expect(shown).toEqual([]);
	});

	it('falls back to the raw id when the show fails', async () => {
		const { driver } = driverFor(async () => {
			throw new Error('404');
		});
		await expect(resolveActorIdLabel(driver, ACCOUNT_EMAIL)).resolves.toBe(ACCOUNT_EMAIL);
	});
});
