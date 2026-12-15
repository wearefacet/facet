// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import {
	chmodSync,
	existsSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync
} from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { configPath } from '../../src/config.js';
import { pendingDevicePath, readPendingDevice, writePendingDevice } from '../../src/auth.js';
import { runConnect } from '../../src/commands/connect.js';
import { DevicePendingError } from '../../src/login.js';
import type { StoredSession } from '../../src/auth.js';

const INSTANCE = 'https://staging.facet.example.com';

const SESSION: StoredSession = {
	access_token: 'at',
	refresh_token: 'rt',
	client_id: 'cid',
	account: 'iam.Account.01A',
	role: 'iam.Roles.editor',
	expires_at: '2030-01-01T00:00:00.000Z'
};

const DEVICE_START = {
	clientId: 'cid',
	device: {
		device_code: 'dev_1',
		user_code: 'BDKM-TVSX',
		verification_uri: `${INSTANCE}/OAuthDevice`,
		verification_uri_complete: `${INSTANCE}/OAuthDevice?user_code=BDKM-TVSX`,
		expires_in: 600,
		interval: 5
	}
};

const ISSUED = { access_token: 'at2', refresh_token: 'rt2', expires_in: 900 };

let root: string;
let configHome: string;
const logs: string[] = [];
const errors: string[] = [];

const startDevice = vi.fn(async () => DEVICE_START);
const awaitDevice = vi.fn(async () => ({ kind: 'approved', issued: ISSUED }) as const);
const finishDevice = vi.fn(async () => SESSION);
const deviceLogin = vi.fn(async () => SESSION);
const sleep = vi.fn(async () => undefined);

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-connect-device-'));
	// Keep the pending-device writes out of the real user config.
	configHome = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-connect-device-xdg-'));
	process.env['XDG_CONFIG_HOME'] = configHome;
	logs.length = 0;
	errors.length = 0;
	writeFileSync(
		configPath(root),
		JSON.stringify({
			targets: { default: { url: INSTANCE } },
			defaultTarget: 'default'
		})
	);
	vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));
	vi.spyOn(console, 'error').mockImplementation((message) => errors.push(message));
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	rmSync(configHome, { recursive: true, force: true });
	delete process.env['XDG_CONFIG_HOME'];
	vi.restoreAllMocks();
	vi.clearAllMocks();
	delete process.env['FACET_LOGIN_FLOW'];
});

describe('connect --device --no-wait', () => {
	it('saves the pending state, prints the instructions, and exits without a session', async () => {
		await runConnect(root, undefined, {
			device: true,
			noWait: true,
			startDevice,
			sleep
		});

		expect(startDevice).toHaveBeenCalledWith(INSTANCE, undefined);
		const pending = readPendingDevice(INSTANCE);
		expect(pending).toEqual({
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: expect.any(String)
		});
		expect(errors.join('\n')).toContain(
			`To sign in, open:  ${DEVICE_START.device.verification_uri_complete}`
		);
		expect(errors.join('\n')).toContain('enter the code: BDKM-TVSX');
		expect(logs.join('\n')).toContain('facet-cli connect --device --resume');
	});

	it('--json prints exactly one object on stdout and never the device code', async () => {
		await runConnect(root, undefined, {
			device: true,
			noWait: true,
			json: true,
			startDevice,
			sleep
		});

		const jsonLines = logs.filter((line) => line.startsWith('{'));
		expect(jsonLines).toHaveLength(1);
		const payload = JSON.parse(jsonLines[0]) as Record<string, string>;
		expect(payload).toEqual({
			verification_uri: DEVICE_START.device.verification_uri,
			verification_uri_complete: DEVICE_START.device.verification_uri_complete,
			user_code: 'BDKM-TVSX',
			expires_at: expect.any(String)
		});
		// The raw device code must not leak into the printed output.
		expect(jsonLines.join('\n')).not.toContain('dev_1');
	});

	it('writes the pending file mode 600', async () => {
		await runConnect(root, undefined, {
			device: true,
			noWait: true,
			startDevice,
			sleep
		});

		expect(statSync(pendingDevicePath()).mode & 0o777).toBe(0o600);
	});

	it('refuses --no-wait together with --resume', async () => {
		await expect(
			runConnect(root, undefined, { device: true, noWait: true, resume: true, startDevice })
		).rejects.toThrow(/--no-wait and --resume cannot be combined/);
	});

	it('refuses --timeout without --resume', async () => {
		await expect(
			runConnect(root, undefined, { device: true, timeout: 30, startDevice })
		).rejects.toThrow(/--timeout belongs to --resume/);
	});
});

describe('connect --device --resume', () => {
	it('completes the session, deletes the pending state, and issues the key', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() + 600_000).toISOString()
		});
		const me = vi.fn(async () => ({ account: { id: SESSION.account }, active_role: SESSION.role }));
		const createApiKey = vi.fn(async () => ({
			id: 'key1',
			key: 'fct_NEWKEY12345',
			display_prefix: 'fct_NEWKEY1',
			expires_at: null
		}));
		const apiFactory = vi.fn(() => ({
			me,
			createApiKey
		})) as unknown as typeof import('../../src/api.js').createApi;

		await runConnect(root, undefined, {
			device: true,
			resume: true,
			yes: true,
			awaitDevice,
			finishDevice,
			apiFactory,
			sleep
		});

		expect(awaitDevice).toHaveBeenCalledWith(
			INSTANCE,
			{ deviceCode: 'dev_1', clientId: 'cid', intervalS: 5, expiresAtMs: expect.any(Number) },
			{ fetchImpl: undefined, sleep, deadlineMs: expect.any(Number) }
		);
		expect(finishDevice).toHaveBeenCalledWith(
			INSTANCE,
			'cid',
			{ kind: 'approved', issued: ISSUED },
			undefined
		);
		expect(
			existsSync(pendingDevicePath())
				? Object.keys(JSON.parse(readFileSync(pendingDevicePath(), 'utf8'))).length
				: 0
		).toBe(0);
		expect(readPendingDevice(INSTANCE)).toBeUndefined();
		const stored = JSON.parse(readFileSync(path.join(root, '.facet.local.json'), 'utf8'));
		expect(stored.apiKeys[INSTANCE].key).toBe('fct_NEWKEY12345');
	});

	it('a timeout raises the pending error and keeps the state', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() + 600_000).toISOString()
		});
		const timeoutAwait = vi.fn(async () => ({ kind: 'timeout' }) as const);

		await expect(
			runConnect(root, undefined, {
				device: true,
				resume: true,
				awaitDevice: timeoutAwait,
				sleep
			})
		).rejects.toBeInstanceOf(DevicePendingError);

		expect(readPendingDevice(INSTANCE)).toBeDefined();
	});

	it('a denial deletes the pending state and fails the run', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() + 600_000).toISOString()
		});
		const deniedAwait = vi.fn(async () => ({ kind: 'denied' }) as const);

		await expect(
			runConnect(root, undefined, {
				device: true,
				resume: true,
				noKey: true,
				awaitDevice: deniedAwait,
				sleep
			})
		).rejects.toThrow(/denied/);
		expect(readPendingDevice(INSTANCE)).toBeUndefined();
	});

	it('an expired pending state is removed and the run fails with a hint', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() - 1000).toISOString()
		});

		await expect(
			runConnect(root, undefined, { device: true, resume: true, startDevice, sleep })
		).rejects.toThrow(/expired/);
		expect(readPendingDevice(INSTANCE)).toBeUndefined();
		expect(awaitDevice).not.toHaveBeenCalled();
	});

	it('with no pending state, the run fails with the start hint', async () => {
		await expect(
			runConnect(root, undefined, { device: true, resume: true, startDevice, sleep })
		).rejects.toThrow(/No device sign-in is waiting/);
		expect(awaitDevice).not.toHaveBeenCalled();
	});

	it('--timeout bounds the wait deadline', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() + 600_000).toISOString()
		});
		await runConnect(root, undefined, {
			device: true,
			resume: true,
			timeout: 30,
			yes: true,
			awaitDevice,
			finishDevice,
			apiFactory: vi.fn(() => ({
				me: vi.fn(async () => ({ account: { id: SESSION.account }, active_role: SESSION.role })),
				createApiKey: vi.fn(async () => ({
					id: 'key1',
					key: 'fct_TIMEOUTK1',
					display_prefix: 'fct_TIMEOU',
					expires_at: null
				}))
			})) as unknown as typeof import('../../src/api.js').createApi,
			sleep
		});

		const call = awaitDevice.mock.calls[0];
		const deadline = (call[2] as { deadlineMs: number }).deadlineMs;
		expect(deadline).toBeLessThanOrEqual(Date.now() + 30_000);
	});
});

describe('connect --device (blocking)', () => {
	it('signs in through the device flow and continues to the key step', async () => {
		const me = vi.fn(async () => ({ account: { id: SESSION.account }, active_role: SESSION.role }));
		const createApiKey = vi.fn(async () => ({
			id: 'key1',
			key: 'fct_BLOCKKEY1',
			display_prefix: 'fct_BLOCKK',
			expires_at: null
		}));
		const apiFactory = vi.fn(() => ({
			me,
			createApiKey
		})) as unknown as typeof import('../../src/api.js').createApi;

		await runConnect(root, undefined, {
			device: true,
			yes: true,
			deviceLogin,
			apiFactory,
			sleep
		});

		expect(deviceLogin).toHaveBeenCalledWith({
			instanceUrl: INSTANCE,
			fetchImpl: undefined,
			sleep
		});
		expect(createApiKey).toHaveBeenCalled();
		expect(logs.join('\n')).toContain(`Signed in to ${INSTANCE} as account ${SESSION.account}`);
	});
});

describe('FACET_LOGIN_FLOW=device', () => {
	it('selects the device flow without --device', async () => {
		process.env['FACET_LOGIN_FLOW'] = 'device';

		await runConnect(root, undefined, {
			noWait: true,
			startDevice,
			sleep
		});

		expect(startDevice).toHaveBeenCalled();
	});

	it('the loopback flow stays the default without the flag or the variable', async () => {
		const login = vi.fn(async () => SESSION);
		await runConnect(root, undefined, { login, noKey: true });
		expect(login).toHaveBeenCalled();
		expect(startDevice).not.toHaveBeenCalled();
	});
});
