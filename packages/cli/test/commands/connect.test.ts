// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { configPath, ConfigError } from '../../src/config.js';
import { localConfigPath, readStoredKey, writeStoredKey } from '../../src/keyfile.js';
import { runConnect } from '../../src/commands/connect.js';

const INSTANCE = 'https://staging.facet.example.com';

const SESSION = {
	access_token: 'at',
	refresh_token: 'rt',
	client_id: 'cid',
	account: 'iam.Account.01A',
	role: 'iam.Roles.editor',
	expires_at: '2030-01-01T00:00:00Z'
};

const EXISTING_KEY = {
	key: 'fct_EXISTINGKEY123456',
	id: 'row_1',
	display_prefix: 'fct_EXISTI',
	role: 'iam.Roles.editor'
};

let root: string;
const logs: string[] = [];

const login = vi.fn();

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-connect-'));
	logs.length = 0;
	writeFileSync(
		configPath(root),
		JSON.stringify({
			app: 'plans',
			outDir: 'dist',
			targets: { default: { url: INSTANCE } },
			defaultTarget: 'default'
		})
	);
	vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));
	login.mockResolvedValue(SESSION);
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	vi.restoreAllMocks();
	vi.clearAllMocks();
});

describe('connect', () => {
	it('signs in, prints the web UI and apikey guidance, and never mints or stores a key', async () => {
		const fetchSpy = vi.spyOn(globalThis, 'fetch');

		await runConnect(root, undefined, { login });

		expect(login).toHaveBeenCalledWith({ instanceUrl: INSTANCE });
		expect(fetchSpy).not.toHaveBeenCalled();
		expect(readStoredKey(root, INSTANCE)).toBeUndefined();
		expect(existsSync(localConfigPath(root))).toBe(false);
		const output = logs.join('\n');
		expect(output).toContain(
			`Signed in to ${INSTANCE} as account ${SESSION.account} (role ${SESSION.role}).`
		);
		expect(output).toContain('The CLI sign-in is app-scoped and cannot issue API keys.');
		expect(output).toContain(`${INSTANCE}/Settings/api-keys`);
		expect(output).toContain('facet-cli apikey --set -');
	});

	it('leaves an existing stored key untouched', async () => {
		writeStoredKey(root, INSTANCE, EXISTING_KEY);

		await runConnect(root, undefined, { login });

		expect(readStoredKey(root, INSTANCE)).toEqual(EXISTING_KEY);
	});

	it('names the target in the apikey command when --target is used', async () => {
		const prod = 'https://facet.example.com';
		writeFileSync(
			configPath(root),
			JSON.stringify({
				targets: { staging: { url: INSTANCE }, prod: { url: prod } },
				defaultTarget: 'staging'
			})
		);

		await runConnect(root, 'prod', { login });

		expect(login).toHaveBeenCalledWith({ instanceUrl: prod });
		expect(logs.join('\n')).toContain('facet-cli apikey --set - --target prod');
		expect(logs.join('\n')).toContain(`${prod}/Settings/api-keys`);
	});

	it('prints one JSON object and never a raw key with --json', async () => {
		await runConnect(root, undefined, { login, json: true });

		expect(logs).toHaveLength(1);
		expect(JSON.parse(logs[0])).toEqual({
			instance: INSTANCE,
			account: SESSION.account,
			role: SESSION.role,
			api_keys_url: `${INSTANCE}/Settings/api-keys`,
			next: 'facet-cli apikey --set -'
		});
	});

	it('connects to --url when the folder has no config and normalizes a trailing slash', async () => {
		rmSync(configPath(root));

		await runConnect(root, undefined, { login, url: `${INSTANCE}/` });

		expect(login).toHaveBeenCalledWith({ instanceUrl: `${INSTANCE}/` });
		expect(readStoredKey(root, INSTANCE)).toBeUndefined();
		const output = logs.join('\n');
		expect(output).toContain(`${INSTANCE}/Settings/api-keys`);
		expect(output).not.toContain(`${INSTANCE}//Settings/api-keys`);
		expect(output).toContain('facet-cli init');
		expect(output).toContain('facet-cli apikey --set -');
	});

	it('refuses --url when a config exists, with or without --target', async () => {
		await expect(runConnect(root, undefined, { login, url: INSTANCE })).rejects.toThrow(/--url/);
		await expect(runConnect(root, 'staging', { login, url: INSTANCE })).rejects.toThrow(
			ConfigError
		);
		expect(login).not.toHaveBeenCalled();
	});

	it('connects against a targets-only config, as a dev stack writes it', async () => {
		writeFileSync(
			configPath(root),
			JSON.stringify({ targets: { dev: { url: INSTANCE } }, defaultTarget: 'dev' })
		);

		await runConnect(root, undefined, { login });

		expect(login).toHaveBeenCalledWith({ instanceUrl: INSTANCE });
		expect(readStoredKey(root, INSTANCE)).toBeUndefined();
		expect(logs.join('\n')).toContain(`${INSTANCE}/Settings/api-keys`);
	});

	it('asks for the Facet URL when there is no config', async () => {
		rmSync(configPath(root));

		await runConnect(root, undefined, {
			login,
			promptFn: async () => INSTANCE
		});

		expect(login).toHaveBeenCalledWith({ instanceUrl: INSTANCE });
		expect(logs.join('\n')).toContain(`${INSTANCE}/Settings/api-keys`);
	});

	it('rejects a --target name when no config exists', async () => {
		rmSync(configPath(root));

		await expect(runConnect(root, 'staging', { login, promptFn: async () => '' })).rejects.toThrow(
			/No facet.config.json/
		);
		expect(login).not.toHaveBeenCalled();
	});
});
