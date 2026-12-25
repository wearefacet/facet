// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { configPath } from '../../src/config.js';
import { appUrl, runDeploy } from '../../src/commands/deploy.js';

const INSTANCE = 'https://staging.facet.example.com';

const apiFake = {
	request: vi.fn(),
	resolveAppId: vi.fn(),
	findAppId: vi.fn(),
	createApp: vi.fn(),
	readApp: vi.fn(),
	listDeployments: vi.fn(),
	setActiveDeployment: vi.fn(),
	deploy: vi.fn()
};

vi.mock('../../src/api.js', () => ({
	ApiError: class ApiError extends Error {
		status: number;
		constructor(message: string, status: number) {
			super(message);
			this.status = status;
		}
	},
	createApi: () => apiFake
}));

let root: string;

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-deploy-'));
	writeFileSync(
		configPath(root),
		JSON.stringify({
			app: 'plans',
			outDir: 'dist',
			spa: true,
			targets: { default: { url: INSTANCE } },
			defaultTarget: 'default'
		})
	);
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	vi.clearAllMocks();
});

function seedBuild(): void {
	mkdirSync(path.join(root, 'dist', 'assets'), { recursive: true });
	writeFileSync(path.join(root, 'dist', 'index.html'), '<h1>plans</h1>');
	writeFileSync(path.join(root, 'dist', 'assets', 'app.js'), 'console.log(1)');
}

describe('appUrl', () => {
	it('keeps https and adds no port for a plain https instance', () => {
		expect(appUrl('https://staging.facet.example.com', 'app.example.com')).toBe(
			'https://app.example.com'
		);
	});

	it('keeps http and the explicit port of the instance', () => {
		expect(appUrl('http://localhost:3000', 'my-app.localhost')).toBe(
			'http://my-app.localhost:3000'
		);
	});

	it('keeps http without a port when the instance has none', () => {
		expect(appUrl('http://localhost', 'my-app.localhost')).toBe('http://my-app.localhost');
	});

	it('drops an explicit default port, as the URL parser normalizes it away', () => {
		expect(appUrl('https://staging.facet.example.com:443', 'app.example.com')).toBe(
			'https://app.example.com'
		);
	});

	it('ignores a path on the instance URL', () => {
		expect(appUrl('https://facet.example.com/inst1/', 'app.example.com')).toBe(
			'https://app.example.com'
		);
	});
});

describe('deploy', () => {
	it('walks the build folder, uploads it activated by default, and prints the result', async () => {
		seedBuild();
		apiFake.resolveAppId.mockResolvedValue('app.App.01H');
		apiFake.readApp.mockResolvedValue({
			data: { host: 'plans.facet.example.com' },
			meta: { id: 'app.App.01H' }
		});
		apiFake.deploy.mockResolvedValue({ id: '01D', revision: 4, activated: true, files: 2 });
		const logs: string[] = [];
		vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));

		await runDeploy(root, {});

		expect(apiFake.deploy).toHaveBeenCalledTimes(1);
		const [appId, body, contentType] = apiFake.deploy.mock.calls[0] as unknown as [
			string,
			Uint8Array,
			string
		];
		expect(appId).toBe('app.App.01H');
		expect(contentType).toContain('multipart/form-data; boundary=');
		const text = new TextDecoder().decode(body);
		expect(text).toContain('"activate":true');
		expect(text).toContain('"spa":true');
		expect(logs.join('\n')).toContain('Deployed revision 4');
		expect(logs.join('\n')).toContain('Active at https://plans.facet.example.com');
	});

	it('rejects a targets-only config, which carries no app to deploy', async () => {
		writeFileSync(
			configPath(root),
			JSON.stringify({ targets: { dev: { url: INSTANCE } }, defaultTarget: 'dev' })
		);

		await expect(runDeploy(root, {})).rejects.toThrow(/has no "app" value/);
		expect(apiFake.deploy).not.toHaveBeenCalled();
	});

	it('plumbs --no-activate into the upload body', async () => {
		seedBuild();
		apiFake.resolveAppId.mockResolvedValue('app.App.01H');
		apiFake.readApp.mockResolvedValue({ data: {}, meta: { id: 'app.App.01H' } });
		apiFake.deploy.mockResolvedValue({ id: '01D', revision: 5, activated: false, files: 2 });
		vi.spyOn(console, 'log').mockImplementation(() => {});

		await runDeploy(root, { target: 'default', note: 'fix nav', activate: false });

		const [, body] = apiFake.deploy.mock.calls[0] as unknown as [string, Uint8Array];
		const text = new TextDecoder().decode(body);
		expect(text).toContain('"activate":false');
		expect(text).toContain('"note":"fix nav"');
	});

	it('prints a session hint when the deploy answers 403 with the stored session', async () => {
		seedBuild();
		apiFake.resolveAppId.mockResolvedValue('app.App.01H');
		apiFake.readApp.mockResolvedValue({ data: {}, meta: { id: 'app.App.01H' } });
		const { ApiError } = await import('../../src/api.js');
		const { writeSession } = await import('../../src/auth.js');
		apiFake.deploy.mockRejectedValue(
			new ApiError('HTTP 403 from /Api/app/app.App.01H/deploy: Forbidden', 403)
		);
		const configHome = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-deploy-config-'));
		vi.stubEnv('XDG_CONFIG_HOME', configHome);
		vi.stubEnv('FACET_TOKEN', '');
		writeSession(INSTANCE, {
			access_token: 'at-1',
			refresh_token: 'rt-1',
			client_id: '01HCLIENT',
			account: '01J9ACCOUNT',
			role: 'admin',
			expires_at: new Date(Date.now() + 3_600_000).toISOString()
		});
		const errors: string[] = [];
		const errorSpy = vi
			.spyOn(console, 'error')
			.mockImplementation((message) => errors.push(message));
		const logSpy = vi.spyOn(console, 'log').mockImplementation(() => {});

		try {
			await expect(runDeploy(root, {})).rejects.toThrow(/Forbidden/);
		} finally {
			vi.unstubAllEnvs();
			errorSpy.mockRestore();
			logSpy.mockRestore();
			rmSync(configHome, { recursive: true, force: true });
		}

		expect(errors.join('\n')).toContain('facet-cli apikey --set -');
	});

	it('prints the app URL with the scheme and port of the instance', async () => {
		writeFileSync(
			configPath(root),
			JSON.stringify({
				app: 'plans',
				outDir: 'dist',
				targets: { default: { url: 'http://localhost:3000' } },
				defaultTarget: 'default'
			})
		);
		seedBuild();
		apiFake.resolveAppId.mockResolvedValue('app.App.01H');
		apiFake.readApp.mockResolvedValue({
			data: { host: 'plans.localhost' },
			meta: { id: 'app.App.01H' }
		});
		apiFake.deploy.mockResolvedValue({ id: '01D', revision: 1, activated: true, files: 2 });
		const logs: string[] = [];
		vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));

		await runDeploy(root, {});

		expect(logs.join('\n')).toContain('Active at http://plans.localhost:3000');
	});
});
