// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { configPath } from '../../src/config.js';
import { writeStoredKey } from '../../src/keyfile.js';
import { runWhoami } from '../../src/commands/whoami.js';

const INSTANCE = 'https://staging.facet.example.com';

let root: string;
let configHome: string;

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-whoami-key-'));
	configHome = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-whoami-key-config-'));
	vi.stubEnv('XDG_CONFIG_HOME', configHome);
	vi.stubEnv('FACET_TOKEN', '');
	writeFileSync(
		configPath(root),
		JSON.stringify({
			targets: { default: { url: INSTANCE } },
			defaultTarget: 'default'
		})
	);
});

afterEach(() => {
	vi.unstubAllEnvs();
	vi.unstubAllGlobals();
	rmSync(root, { recursive: true, force: true });
	rmSync(configHome, { recursive: true, force: true });
	vi.restoreAllMocks();
});

describe('whoami with a stored API key only', () => {
	it('prints the account using the key as the bearer token', async () => {
		writeStoredKey(root, INSTANCE, {
			key: 'fct_stored_key',
			id: null,
			display_prefix: 'fct_stored',
			role: 'iam.Roles.editor'
		});
		const fetchImpl = vi.fn().mockResolvedValue({
			ok: true,
			status: 200,
			text: async () =>
				JSON.stringify({
					account: { id: 'iam.Account.01A', email: 'op@example.com' },
					active_role: 'iam.Roles.editor'
				})
		} as unknown as Response);
		vi.stubGlobal('fetch', fetchImpl);
		const logs: string[] = [];
		vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));

		await runWhoami(root);

		expect(logs).toEqual([
			`instance: ${INSTANCE}`,
			'account:  op@example.com',
			'role:     iam.Roles.editor',
			'app:      none (facet.config.json has no "app")'
		]);
		expect(fetchImpl).toHaveBeenCalledTimes(1);
		const [url, init] = fetchImpl.mock.calls[0] as unknown as [URL, RequestInit];
		expect(String(url)).toBe(`${INSTANCE}/Api/iam/me`);
		expect((init.headers as Record<string, string>)['authorization']).toBe('Bearer fct_stored_key');
	});
});
