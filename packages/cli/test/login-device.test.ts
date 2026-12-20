// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { afterEach, describe, expect, it, vi } from 'vitest';
import {
	awaitDeviceApproval,
	browserLaunch,
	loginDevice,
	pollDeviceToken,
	requestDeviceAuthorization,
	type DeviceAuthorization
} from '../src/login.js';
import { writeSession, type StoredSession } from '../src/auth.js';

vi.mock('../src/auth.js', async (importOriginal) => {
	const actual = await importOriginal<typeof import('../src/auth.js')>();
	return { ...actual, writeSession: vi.fn() };
});

const writeSessionMock = vi.mocked(writeSession);

afterEach(() => {
	vi.restoreAllMocks();
	writeSessionMock.mockClear();
});

const INSTANCE = 'https://facet.example.com';
const CLIENT_ID = '01HCLIENT';

const DEVICE_AUTH: DeviceAuthorization = {
	device_code: 'dev_abc123',
	user_code: 'BDKM-TVSX',
	verification_uri: 'https://facet.example.com/OAuthDevice',
	verification_uri_complete: 'https://facet.example.com/OAuthDevice?user_code=BDKM-TVSX',
	expires_in: 600,
	interval: 5
};

const TOKENS = {
	access_token: 'at_1',
	refresh_token: 'rt_1',
	expires_in: 900
};

function jsonResponse(status: number, body: unknown): Response {
	return {
		ok: status >= 200 && status < 300,
		status,
		json: async () => body,
		text: async () => JSON.stringify(body)
	} as unknown as Response;
}

function routedFetch(routes: Record<string, (url: URL, init: RequestInit) => Response>): {
	fetch: ReturnType<typeof vi.fn>;
	calls: { url: URL; init: RequestInit }[];
} {
	const calls: { url: URL; init: RequestInit }[] = [];
	const fetchImpl = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
		const url = new URL(String(input));
		calls.push({ url, init: init ?? {} });
		const route = routes[url.pathname];
		if (!route) throw new Error(`unexpected request: ${url.pathname}`);
		return route(url, init ?? {});
	});
	return { fetch: fetchImpl, calls };
}

/** A fetch that serves the whole happy device flow. */
function happyFetch(): ReturnType<typeof routedFetch> {
	return routedFetch({
		'/OAuth/client-info': () => jsonResponse(200, { client_id: CLIENT_ID, slug: 'facet-cli' }),
		'/OAuth/device_authorization': () => jsonResponse(200, DEVICE_AUTH),
		'/OAuth/token': () => jsonResponse(200, TOKENS),
		'/Api/iam/me': () =>
			jsonResponse(200, { account: { id: 'acc@example.com' }, active_role: 'iam.Roles.admin' })
	});
}

/** Counts the sleeps and never really waits. */
function fakeSleep(): { sleep: (ms: number) => Promise<void>; delays: number[] } {
	const delays: number[] = [];
	return {
		delays,
		sleep: async (ms: number) => {
			delays.push(ms);
		}
	};
}

describe('requestDeviceAuthorization', () => {
	it('posts the client id as a form and returns the code pair', async () => {
		const { fetch, calls } = routedFetch({
			'/OAuth/device_authorization': () => jsonResponse(200, DEVICE_AUTH)
		});

		const device = await requestDeviceAuthorization(INSTANCE, CLIENT_ID, fetch as typeof fetch);

		expect(device).toEqual(DEVICE_AUTH);
		expect(calls).toHaveLength(1);
		const body = String(calls[0].init.body);
		expect(body).toContain(`client_id=${encodeURIComponent(CLIENT_ID)}`);
	});

	it('maps a refused client to a clear error', async () => {
		const { fetch } = routedFetch({
			'/OAuth/device_authorization': () => jsonResponse(400, { error: 'unauthorized_client' })
		});

		await expect(
			requestDeviceAuthorization(INSTANCE, CLIENT_ID, fetch as typeof fetch)
		).rejects.toThrow(/device sign-in request failed.*unauthorized_client/s);
	});

	it('rejects a verification URL outside the instance HTTPS origin', async () => {
		for (const url of [
			'http://facet.example.com/OAuthDevice',
			'https://evil.example.com/OAuthDevice?user_code=BDKM-TVSX',
			'https://facet.example.com.evil.example/OAuthDevice?user_code=BDKM-TVSX'
		]) {
			const { fetch } = routedFetch({
				'/OAuth/device_authorization': () =>
					jsonResponse(200, {
						...DEVICE_AUTH,
						verification_uri_complete: url
					})
			});

			await expect(
				requestDeviceAuthorization(INSTANCE, CLIENT_ID, fetch as typeof fetch)
			).rejects.toThrow(/outside the expected HTTPS origin/);
		}
	});

	it('rejects a malformed verification URL', async () => {
		const { fetch } = routedFetch({
			'/OAuth/device_authorization': () =>
				jsonResponse(200, { ...DEVICE_AUTH, verification_uri: 'not a url' })
		});

		await expect(
			requestDeviceAuthorization(INSTANCE, CLIENT_ID, fetch as typeof fetch)
		).rejects.toThrow(/invalid verification_uri/);
	});
});

describe('browserLaunch', () => {
	it('uses rundll32 directly on Windows, never cmd.exe', () => {
		const url = 'https://facet.example.com/OAuthDevice?user_code=BDKM-TVSX&x=$(calc)';
		const launch = browserLaunch(url, 'win32');

		expect(launch).toEqual({ command: 'rundll32', args: ['url.dll,FileProtocolHandler', url] });
		expect(launch.command).not.toBe('cmd');
		expect(launch.args).not.toContain('/c');
	});

	it('uses the platform opener on macOS and Linux', () => {
		expect(browserLaunch('https://facet.example.com', 'darwin')).toEqual({
			command: 'open',
			args: ['https://facet.example.com']
		});
		expect(browserLaunch('https://facet.example.com', 'linux')).toEqual({
			command: 'xdg-open',
			args: ['https://facet.example.com']
		});
	});
});

describe('pollDeviceToken', () => {
	it('returns pending for authorization_pending', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'authorization_pending' })
		});
		expect(
			await pollDeviceToken(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID },
				fetch as typeof fetch
			)
		).toEqual({ kind: 'pending' });
	});

	it('returns slow_down for slow_down', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'slow_down' })
		});
		expect(
			await pollDeviceToken(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID },
				fetch as typeof fetch
			)
		).toEqual({ kind: 'slow_down' });
	});

	it('returns denied for access_denied', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'access_denied' })
		});
		expect(
			await pollDeviceToken(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID },
				fetch as typeof fetch
			)
		).toEqual({ kind: 'denied' });
	});

	it('returns expired for expired_token', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'expired_token' })
		});
		expect(
			await pollDeviceToken(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID },
				fetch as typeof fetch
			)
		).toEqual({ kind: 'expired' });
	});

	it('raises for an unexpected error', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'invalid_grant' })
		});
		await expect(
			pollDeviceToken(INSTANCE, { deviceCode: 'd', clientId: CLIENT_ID }, fetch as typeof fetch)
		).rejects.toThrow(/device sign-in failed.*invalid_grant/s);
	});

	it('sends the device grant urn and both identifiers', async () => {
		const { fetch, calls } = routedFetch({
			'/OAuth/token': () => jsonResponse(200, TOKENS)
		});
		await pollDeviceToken(
			INSTANCE,
			{ deviceCode: 'dev_1', clientId: CLIENT_ID },
			fetch as typeof fetch
		);
		const body = String(calls[0].init.body);
		expect(body).toContain('grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code');
		expect(body).toContain('device_code=dev_1');
	});
});

describe('awaitDeviceApproval', () => {
	it('waits between polls and returns the tokens on approval', async () => {
		let polls = 0;
		const { fetch } = routedFetch({
			'/OAuth/token': () => {
				polls += 1;
				return polls < 3
					? jsonResponse(400, { error: 'authorization_pending' })
					: jsonResponse(200, TOKENS);
			}
		});
		const { sleep, delays } = fakeSleep();

		const outcome = await awaitDeviceApproval(
			INSTANCE,
			{ deviceCode: 'd', clientId: CLIENT_ID, intervalS: 5, expiresAtMs: Date.now() + 60_000 },
			{ fetchImpl: fetch as typeof fetch, sleep }
		);

		expect(outcome).toEqual({ kind: 'approved', issued: TOKENS });
		expect(polls).toBe(3);
		expect(delays).toEqual([5000, 5000, 5000]);
	});

	it('widens the interval by 5 s on slow_down', async () => {
		let polls = 0;
		const { fetch } = routedFetch({
			'/OAuth/token': () => {
				polls += 1;
				if (polls === 1) return jsonResponse(400, { error: 'slow_down' });
				return jsonResponse(200, TOKENS);
			}
		});
		const { sleep, delays } = fakeSleep();

		const outcome = await awaitDeviceApproval(
			INSTANCE,
			{ deviceCode: 'd', clientId: CLIENT_ID, intervalS: 5, expiresAtMs: Date.now() + 60_000 },
			{ fetchImpl: fetch as typeof fetch, sleep }
		);

		expect(outcome).toEqual({ kind: 'approved', issued: TOKENS });
		expect(delays).toEqual([5000, 10000]);
	});

	it('returns denied on access_denied', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'access_denied' })
		});
		const { sleep } = fakeSleep();

		expect(
			await awaitDeviceApproval(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID, intervalS: 5, expiresAtMs: Date.now() + 60_000 },
				{ fetchImpl: fetch as typeof fetch, sleep }
			)
		).toEqual({ kind: 'denied' });
	});

	it('returns expired on expired_token', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'expired_token' })
		});
		const { sleep } = fakeSleep();

		expect(
			await awaitDeviceApproval(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID, intervalS: 5, expiresAtMs: Date.now() + 60_000 },
				{ fetchImpl: fetch as typeof fetch, sleep }
			)
		).toEqual({ kind: 'expired' });
	});

	it('returns timeout once the deadline passes', async () => {
		const { fetch } = routedFetch({
			'/OAuth/token': () => jsonResponse(400, { error: 'authorization_pending' })
		});
		const { sleep } = fakeSleep();

		expect(
			await awaitDeviceApproval(
				INSTANCE,
				{ deviceCode: 'd', clientId: CLIENT_ID, intervalS: 5, expiresAtMs: Date.now() + 60_000 },
				{
					fetchImpl: fetch as typeof fetch,
					sleep,
					deadlineMs: Date.now() - 1
				}
			)
		).toEqual({ kind: 'timeout' });
	});
});

describe('loginDevice', () => {
	it('runs the happy path and stores the session', async () => {
		const { fetch } = happyFetch();
		const { sleep } = fakeSleep();
		const logs: string[] = [];
		let opened = '';
		const openBrowser = async (url: string) => {
			opened = url;
		};

		const session = await loginDevice({
			instanceUrl: INSTANCE,
			fetchImpl: fetch as typeof fetch,
			sleep,
			openBrowser,
			log: (line) => logs.push(line)
		});

		expect(session).toMatchObject({
			access_token: 'at_1',
			refresh_token: 'rt_1',
			client_id: CLIENT_ID,
			account: 'acc@example.com',
			role: 'iam.Roles.admin'
		});
		expect(writeSessionMock).toHaveBeenCalledWith(INSTANCE, session);
		expect(opened).toBe(DEVICE_AUTH.verification_uri_complete);
		expect(logs.join('\n')).toContain(
			`To sign in, open:  ${DEVICE_AUTH.verification_uri_complete}`
		);
		expect(logs.join('\n')).toContain(`enter the code: ${DEVICE_AUTH.user_code}`);
		expect(logs.join('\n')).toContain('The code expires in 10 minutes.');
	});

	it('prints the instructions to the log, never the raw tokens', async () => {
		const { fetch } = happyFetch();
		const { sleep } = fakeSleep();
		const logs: string[] = [];

		await loginDevice({
			instanceUrl: INSTANCE,
			fetchImpl: fetch as typeof fetch,
			sleep,
			openBrowser: async () => undefined,
			log: (line) => logs.push(line)
		});

		const printed = logs.join('\n');
		expect(printed).not.toContain('at_1');
		expect(printed).not.toContain('rt_1');
		expect(printed).not.toContain('dev_abc123');
	});

	it('continues when the browser opener fails', async () => {
		const { fetch } = happyFetch();
		const { sleep } = fakeSleep();
		const logs: string[] = [];
		const openBrowser = async () => {
			throw new Error('no helper');
		};

		const session = await loginDevice({
			instanceUrl: INSTANCE,
			fetchImpl: fetch as typeof fetch,
			sleep,
			openBrowser,
			log: (line) => logs.push(line)
		});

		expect(session.access_token).toBe('at_1');
		expect(logs.join('\n')).toContain('Cannot open a browser automatically.');
	});

	it('raises a clear error when the request is denied', async () => {
		const { fetch, calls } = routedFetch({
			'/OAuth/client-info': () => jsonResponse(200, { client_id: CLIENT_ID, slug: 'facet-cli' }),
			'/OAuth/device_authorization': () => jsonResponse(200, DEVICE_AUTH),
			'/OAuth/token': () => jsonResponse(400, { error: 'access_denied' })
		});
		const { sleep } = fakeSleep();

		await expect(
			loginDevice({
				instanceUrl: INSTANCE,
				fetchImpl: fetch as typeof fetch,
				sleep,
				openBrowser: async () => undefined,
				log: () => undefined
			})
		).rejects.toThrow(/denied/);
		expect(calls.filter((c) => c.url.pathname === '/OAuth/token')).toHaveLength(1);
	});

	it('raises a clear error when the code expires', async () => {
		const { fetch } = routedFetch({
			'/OAuth/client-info': () => jsonResponse(200, { client_id: CLIENT_ID, slug: 'facet-cli' }),
			'/OAuth/device_authorization': () => jsonResponse(200, DEVICE_AUTH),
			'/OAuth/token': () => jsonResponse(400, { error: 'expired_token' })
		});
		const { sleep } = fakeSleep();

		await expect(
			loginDevice({
				instanceUrl: INSTANCE,
				fetchImpl: fetch as typeof fetch,
				sleep,
				openBrowser: async () => undefined,
				log: () => undefined
			})
		).rejects.toThrow(/expired/);
	});
});

describe('StoredSession shape', () => {
	it('keeps the same fields the loopback flow stores', async () => {
		const { fetch } = happyFetch();
		const { sleep } = fakeSleep();

		const session = await loginDevice({
			instanceUrl: INSTANCE,
			fetchImpl: fetch as typeof fetch,
			sleep,
			openBrowser: async () => undefined,
			log: () => undefined
		});

		const keys = Object.keys(session).sort();
		expect(keys).toEqual(
			['access_token', 'account', 'client_id', 'expires_at', 'refresh_token', 'role'].sort()
		);
	});
});
