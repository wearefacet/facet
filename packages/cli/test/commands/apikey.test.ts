// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { configPath } from '../../src/config.js';
import { readStoredKey, writeStoredKey } from '../../src/keyfile.js';
import { runApikey, runApikeySet } from '../../src/commands/apikey.js';

const INSTANCE = 'https://staging.facet.example.com';

const KEY = {
	key: 'fct_6VBSG6PYWQDNFV3P7HQKXST2E9R',
	id: '06H1G3VT6CC3J5WVRTEBGGWYQ5',
	display_prefix: 'fct_6VBSG6',
	role: 'iam.Roles.editor'
};

let root: string;
let written: string;

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-apikey-'));
	written = '';
	writeFileSync(
		configPath(root),
		JSON.stringify({
			app: 'plans',
			outDir: 'dist',
			targets: {
				default: { url: INSTANCE },
				prod: { url: 'https://facet.example.com' }
			},
			defaultTarget: 'default'
		})
	);
	vi.spyOn(process.stdout, 'write').mockImplementation((chunk) => {
		written += String(chunk);
		return true;
	});
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	vi.restoreAllMocks();
});

describe('apikey', () => {
	it('prints the stored key for the default target, nothing else', async () => {
		writeStoredKey(root, INSTANCE, KEY);

		await runApikey(root);

		expect(written).toBe(`${KEY.key}\n`);
	});

	it('honours --target', async () => {
		writeStoredKey(root, 'https://facet.example.com', { ...KEY, key: 'fct_PROD' });

		await runApikey(root, 'prod');

		expect(written).toBe('fct_PROD\n');
	});

	it('fails when no key is stored and names the web UI page', async () => {
		await expect(runApikey(root)).rejects.toThrow(/No API key stored/);
		await expect(runApikey(root)).rejects.toThrow(/Settings\/api-keys/);
		expect(written).toBe('');
	});

	it('fails when the stored key has expired and names the web UI page', async () => {
		writeStoredKey(root, INSTANCE, { ...KEY, expires_at: '2000-01-01T00:00:00Z' });

		await expect(runApikey(root)).rejects.toThrow(/expired/);
		await expect(runApikey(root)).rejects.toThrow(/Settings\/api-keys/);
	});
});

describe('apikey --set', () => {
	const NEW_KEY = 'fct_AB3DE5G7I9K1L3M5';
	const logs: string[] = [];
	let fetchCalls: Array<{ url: URL; init: RequestInit }>;

	function setFetch(me: Response, keys: Response | null): typeof fetch {
		return (async (input: RequestInfo | URL, init?: RequestInit) => {
			const url = new URL(String(input));
			fetchCalls.push({ url, init: init ?? {} });
			if (url.pathname === '/Api/iam/me') return me;
			if (url.pathname === '/Api/iam/keys' && keys) return keys;
			throw new Error(`unexpected request: ${url.pathname}`);
		}) as unknown as typeof fetch;
	}

	function jsonResponse(status: number, body: unknown): Response {
		return {
			ok: status >= 200 && status < 300,
			status,
			json: async () => body,
			text: async () => JSON.stringify(body)
		} as unknown as Response;
	}

	beforeEach(() => {
		fetchCalls = [];
		logs.length = 0;
		vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));
	});

	it('validates the key, stores it with the list fields, and never echoes it', async () => {
		const fetchImpl = setFetch(
			jsonResponse(200, { account: { id: 'acc1' }, active_role: 'iam.Roles.admin' }),
			jsonResponse(200, [
				{
					id: 'row_1',
					name: 'ci',
					display_prefix: NEW_KEY.slice(0, 10),
					role_id: 'iam.Roles.admin',
					created_at: '2026-01-01T00:00:00Z',
					expires_at: null,
					last_used_at: null,
					revoked_at: null
				}
			])
		);

		await runApikeySet(root, undefined, NEW_KEY, { fetchImpl });

		const stored = readStoredKey(root, INSTANCE);
		expect(stored).toEqual({
			key: NEW_KEY,
			id: 'row_1',
			display_prefix: NEW_KEY.slice(0, 10),
			role: 'iam.Roles.admin'
		});
		// The bearer header rode both reads.
		expect(
			fetchCalls.every((call) => {
				const headers = call.init.headers as Record<string, string>;
				return headers['authorization'] === `Bearer ${NEW_KEY}`;
			})
		).toBe(true);
		// The raw key never appears in the run's output.
		expect(logs.join('\n')).not.toContain(NEW_KEY);
		expect(written).toBe('');
		expect(logs.join('\n')).toContain(
			`Stored API key ${NEW_KEY.slice(0, 10)} (role iam.Roles.admin).`
		);
	});

	it('reads the key from stdin with --set -', async () => {
		const stdin = process.stdin as unknown as { readable: boolean };
		expect(typeof stdin).toBe('object');

		// Feed one line through a real stream so the `for await` path runs.
		const { Readable } = await import('node:stream');
		const original = Object.getOwnPropertyDescriptor(process, 'stdin');
		const piped = Readable.from([`${NEW_KEY}\n`]);
		Object.defineProperty(process, 'stdin', {
			value: piped,
			configurable: true
		});
		try {
			const fetchImpl = setFetch(
				jsonResponse(200, { account: { id: 'acc1' }, active_role: 'iam.Roles.viewer' }),
				jsonResponse(200, [])
			);

			await runApikeySet(root, undefined, '-', { fetchImpl });
		} finally {
			if (original) Object.defineProperty(process, 'stdin', original);
		}

		const stored = readStoredKey(root, INSTANCE);
		expect(stored).toEqual({
			key: NEW_KEY,
			id: null,
			display_prefix: NEW_KEY.slice(0, 10),
			role: 'iam.Roles.viewer'
		});
	});

	it('stores nothing when the key is refused', async () => {
		const fetchImpl = setFetch(jsonResponse(401, { error: 'unauthorized' }), null);

		await expect(runApikeySet(root, undefined, NEW_KEY, { fetchImpl })).rejects.toThrow(
			/Nothing was stored/
		);
		expect(readStoredKey(root, INSTANCE)).toBeUndefined();
		expect(logs.join('\n')).not.toContain(NEW_KEY);
	});

	it('stores nothing when no key is given', async () => {
		await expect(runApikeySet(root, undefined, undefined)).rejects.toThrow(/--set <key>/);
		expect(readStoredKey(root, INSTANCE)).toBeUndefined();
	});
});
