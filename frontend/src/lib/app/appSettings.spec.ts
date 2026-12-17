// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, it, expect } from 'vitest';
import {
	buildSettingsPatch,
	settingsChangedSections,
	settingsDraftFromApp
} from './appSettings.js';
import type { AppContent, AppHostingConfig } from './appTypes.js';

const hosting: AppHostingConfig = [
	{ scheme: 'https', host_pattern: '*.apps.example.test', port: null, exceptions: [] }
];

function app(): AppContent {
	return {
		slug: 'medtech',
		name: 'Medtech',
		description: 'Care portal',
		client_type: 'public',
		status: 'active',
		allowed_origins: ['https://medtech.apps.example.test', 'http://localhost:5173'],
		redirect_uris: [
			'https://medtech.apps.example.test/oauth/callback',
			'http://localhost:5173/oauth/callback'
		],
		compatible_roles: ['iam.Roles.admin']
	};
}

describe('appSettings — draft', () => {
	it('strips automatic origins and redirect domains from the draft', () => {
		const draft = settingsDraftFromApp(app(), hosting);
		expect(draft.redirectDomains).toEqual(['http://localhost:5173']);
		expect(draft.allowedOrigins).toEqual(['http://localhost:5173']);
	});
});

describe('appSettings — patch', () => {
	it('is empty for an unchanged draft', () => {
		const source = app();
		const draft = settingsDraftFromApp(source, hosting);
		expect(buildSettingsPatch(source, draft, hosting)).toEqual({});
	});

	it('sends only changed fields and clears host with null', () => {
		const source = { ...app(), host: 'hr.example.com' };
		const draft = settingsDraftFromApp(source, hosting);
		draft.name = 'Medtech Portal';
		draft.host = '';
		const patch = buildSettingsPatch(source, draft, hosting);
		expect(patch).toEqual({ name: 'Medtech Portal', host: null });
		expect(settingsChangedSections(patch)).toEqual(['identity', 'address']);
	});

	it('keeps custom entries and never adds automatic entries on save', () => {
		const source = app();
		const draft = settingsDraftFromApp(source, hosting);
		draft.redirectDomains.push('https://dev.example.com');
		const patch = buildSettingsPatch(source, draft, hosting);
		expect(patch).toEqual({
			redirect_uris: [
				'http://localhost:5173/oauth/callback',
				'https://dev.example.com/oauth/callback'
			]
		});
	});

	it('clears a stored host when no_asset turns on', () => {
		const source = { ...app(), host: 'hr.example.com' };
		const draft = settingsDraftFromApp(source, hosting);
		draft.noAsset = true;
		draft.host = '';
		const patch = buildSettingsPatch(source, draft, hosting);
		expect(patch).toEqual({ host: null, no_asset: true });
		expect(settingsChangedSections(patch)).toEqual(['address', 'launcher']);
	});
});
