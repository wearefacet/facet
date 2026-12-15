// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { configPath } from '../../src/config.js';
import { pendingDevicePath, readPendingDevice, writePendingDevice } from '../../src/auth.js';
import { runLogin } from '../../src/commands/login.js';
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
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-login-device-'));
	// Keep the pending-device writes out of the real user config.
	configHome = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-login-device-xdg-'));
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

describe('login --device --no-wait', () => {
	it('saves the pending state, prints the URL, and exits without a session', async () => {
		await runLogin(root, undefined, { device: true, noWait: true, startDevice, sleep });

		expect(startDevice).toHaveBeenCalledWith(INSTANCE, undefined);
		expect(readPendingDevice(INSTANCE)).toEqual({
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: expect.any(String)
		});
		expect(errors.join('\n')).toContain('enter the code: BDKM-TVSX');
		expect(logs.join('\n')).toContain('facet-cli login --device --resume');
		expect(existsSync(pendingDevicePath())).toBe(true);
	});

	it('the device-only flags need --device', async () => {
		await expect(runLogin(root, undefined, { noWait: true, startDevice })).rejects.toThrow(
			/need --device/
		);
		expect(startDevice).not.toHaveBeenCalled();
	});
});

describe('login --device --resume', () => {
	it('completes the session and deletes the pending state', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() + 600_000).toISOString()
		});

		await runLogin(root, undefined, {
			device: true,
			resume: true,
			awaitDevice,
			finishDevice,
			sleep
		});

		expect(finishDevice).toHaveBeenCalledWith(
			INSTANCE,
			'cid',
			{ kind: 'approved', issued: ISSUED },
			undefined
		);
		expect(readPendingDevice(INSTANCE)).toBeUndefined();
		expect(logs.join('\n')).toContain(`Signed in to ${INSTANCE} as account ${SESSION.account}`);
	});

	it('a timeout keeps the pending state and raises the pending error', async () => {
		writePendingDevice(INSTANCE, {
			device_code: 'dev_1',
			client_id: 'cid',
			interval: 5,
			expires_at: new Date(Date.now() + 600_000).toISOString()
		});
		const timeoutAwait = vi.fn(async () => ({ kind: 'timeout' }) as const);

		await expect(
			runLogin(root, undefined, { device: true, resume: true, awaitDevice: timeoutAwait, sleep })
		).rejects.toBeInstanceOf(DevicePendingError);
		expect(readPendingDevice(INSTANCE)).toBeDefined();
	});

	it('with no pending state, the run fails with the start hint', async () => {
		await expect(
			runLogin(root, undefined, { device: true, resume: true, startDevice, sleep })
		).rejects.toThrow(/No device sign-in is waiting/);
	});
});

describe('login --device (blocking)', () => {
	it('signs in through the device flow and prints the outcome', async () => {
		await runLogin(root, undefined, { device: true, deviceLogin, sleep });

		expect(deviceLogin).toHaveBeenCalledWith({
			instanceUrl: INSTANCE,
			fetchImpl: undefined,
			sleep
		});
		expect(logs.join('\n')).toContain(`Signed in to ${INSTANCE} as account ${SESSION.account}`);
	});
});

describe('FACET_LOGIN_FLOW=device', () => {
	it('selects the device flow for login without --device', async () => {
		process.env['FACET_LOGIN_FLOW'] = 'device';
		await runLogin(root, undefined, { deviceLogin, sleep });
		expect(deviceLogin).toHaveBeenCalled();
	});
});
