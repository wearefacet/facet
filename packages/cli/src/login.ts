// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import http from 'node:http';
import { ApiError, requestJson } from './api.js';
import { writeSession, type StoredSession } from './auth.js';
import { errorMessage } from './util.js';

/** Raised when the sign-in flow cannot complete. */
export class LoginError extends Error {
	constructor(message: string) {
		super(message);
		this.name = 'LoginError';
	}
}

/** The CLI's first-party app registration slug. */
export const CLI_SLUG = 'facet-cli';

/** How long the CLI waits for the browser round-trip before giving up. */
const LOGIN_TIMEOUT_MS = 5 * 60_000;

export interface ClientInfo {
	slug: string;
	client_id: string;
	name: string;
	client_type: string;
}

/**
 * Resolves the `facet-cli` registration on one instance. Every failure path
 * of the endpoint returns the same 404, so the error cannot disclose
 * whether a draft registration exists.
 */
export async function resolveClientInfo(
	instanceUrl: string,
	fetchImpl: typeof fetch = fetch
): Promise<ClientInfo> {
	const query = new URLSearchParams({ slug: CLI_SLUG });
	const info = await requestJson<ClientInfo>(
		instanceUrl,
		`/OAuth/client-info?${query.toString()}`,
		{
			fetchImpl
		}
	).catch((error) => {
		if (error instanceof ApiError && error.status === 404) {
			throw new LoginError(`No active "${CLI_SLUG}" app registration found on ${instanceUrl}.`);
		}
		throw error;
	});
	if (typeof info?.client_id !== 'string' || info.client_id === '') {
		throw new LoginError(`${instanceUrl} returned a client-info body without a client_id.`);
	}
	return info;
}

/** The S256 challenge for one verifier: base64url(SHA-256(verifier)). */
export function challengeFor(verifier: string): string {
	return createHash('sha256').update(verifier).digest('base64url');
}

/** A fresh PKCE pair: a 43-character verifier and its S256 challenge. */
export function createPkcePair(): { code_verifier: string; code_challenge: string } {
	const code_verifier = randomBytes(32).toString('base64url');
	return { code_verifier, code_challenge: challengeFor(code_verifier) };
}

export interface AuthorizeParams {
	clientId: string;
	redirectUri: string;
	codeChallenge: string;
	state: string;
}

/** Builds the authorize URL the browser opens for the consent screen. */
export function buildAuthorizeUrl(instanceUrl: string, params: AuthorizeParams): string {
	const url = new URL('/OAuth/authorize', instanceUrl);
	url.searchParams.set('response_type', 'code');
	url.searchParams.set('client_id', params.clientId);
	url.searchParams.set('redirect_uri', params.redirectUri);
	url.searchParams.set('code_challenge', params.codeChallenge);
	url.searchParams.set('code_challenge_method', 'S256');
	url.searchParams.set('state', params.state);
	return url.toString();
}

/** What the instance delivered back to the loopback server. */
export interface CallbackResult {
	code?: string;
	state?: string;
	error?: string;
	error_description?: string;
}

export interface CallbackHandle {
	/** The `redirect_uri` presented at authorize and token time. */
	redirectUri: string;
	waitForCallback(): Promise<CallbackResult>;
	close(): void;
}

/**
 * Starts a one-shot callback server on an ephemeral loopback port. Bound to
 * `127.0.0.1` (not the `localhost` name) so the browser cannot resolve to
 * IPv6 and miss a single-stack listener.
 */
export function startCallbackServer(): Promise<CallbackHandle> {
	return new Promise((resolveServer) => {
		let deliver: ((result: CallbackResult) => void) | undefined;
		// A callback may land before the caller starts listening — keep it.
		let buffered: CallbackResult | undefined;
		let timer: NodeJS.Timeout | undefined;

		const server = http.createServer((request, response) => {
			const url = new URL(request.url ?? '/', 'http://127.0.0.1');
			if (url.pathname !== '/callback') {
				response.writeHead(404);
				response.end();
				return;
			}
			clearTimeout(timer);
			const result: CallbackResult = {
				code: url.searchParams.get('code') ?? undefined,
				state: url.searchParams.get('state') ?? undefined,
				error: url.searchParams.get('error') ?? undefined,
				error_description: url.searchParams.get('error_description') ?? undefined
			};
			response.writeHead(200, { 'content-type': 'text/html' });
			response.end(
				'<!doctype html><title>Facet CLI</title>' +
					'<p>Sign-in complete. You can close this window.</p>'
			);
			const pending = deliver;
			if (pending !== undefined) {
				deliver = undefined;
				pending(result);
			} else {
				buffered = result;
			}
		});

		server.listen(0, '127.0.0.1', () => {
			const address = server.address();
			const port = typeof address === 'object' && address !== null ? address.port : 0;
			resolveServer({
				redirectUri: `http://127.0.0.1:${port}/callback`,
				waitForCallback: () =>
					new Promise<CallbackResult>((resolve, reject) => {
						if (buffered !== undefined) {
							resolve(buffered);
							return;
						}
						deliver = resolve;
						timer = setTimeout(() => {
							deliver = undefined;
							reject(
								new LoginError(
									'Timed out waiting for the browser sign-in. Open the authorize URL in a browser that can reach the instance, then start again. ' +
										'If the browser runs on another machine, use: facet-cli connect --device'
								)
							);
						}, LOGIN_TIMEOUT_MS);
					}),
				close: () => {
					clearTimeout(timer);
					deliver = undefined;
					// Drop keep-alive sockets so the process never lingers.
					server.closeAllConnections();
					server.close();
				}
			});
		});
	});
}

export interface TokenIssuance {
	access_token: string;
	refresh_token: string;
	expires_in: number;
}

/** Exchanges the authorization code for tokens with the PKCE verifier. */
export async function exchangeCode(
	instanceUrl: string,
	params: { code: string; redirectUri: string; clientId: string; codeVerifier: string },
	fetchImpl: typeof fetch = fetch
): Promise<TokenIssuance> {
	const body = new URLSearchParams({
		grant_type: 'authorization_code',
		code: params.code,
		redirect_uri: params.redirectUri,
		client_id: params.clientId,
		code_verifier: params.codeVerifier
	});

	let response: Response;
	try {
		response = await fetchImpl(new URL('/OAuth/token', instanceUrl), {
			method: 'POST',
			headers: { 'content-type': 'application/x-www-form-urlencoded' },
			body
		});
	} catch (error) {
		throw new LoginError(
			`Cannot reach ${instanceUrl} to exchange the code: ${errorMessage(error)}`
		);
	}
	if (!response.ok) {
		throw new LoginError(await oauthFailure(response));
	}
	return parseIssuance(response);
}

/** Validates the token endpoint's success body. Shared by both grants. */
async function parseIssuance(response: Response): Promise<TokenIssuance> {
	const payload = (await response.json().catch(() => null)) as Partial<TokenIssuance> | null;
	if (
		payload === null ||
		typeof payload.access_token !== 'string' ||
		payload.access_token === '' ||
		typeof payload.refresh_token !== 'string' ||
		payload.refresh_token === '' ||
		typeof payload.expires_in !== 'number' ||
		payload.expires_in <= 0
	) {
		throw new LoginError('The token endpoint returned an unusable response.');
	}
	return {
		access_token: payload.access_token,
		refresh_token: payload.refresh_token,
		expires_in: payload.expires_in
	};
}

/** Reads the OAuth error name out of a failed token response. */
async function oauthFailure(response: Response, label = 'token exchange'): Promise<string> {
	let detail = `HTTP ${response.status}`;
	try {
		const body = (await response.json()) as { error?: unknown; error_description?: unknown };
		if (typeof body.error === 'string' && body.error !== '') {
			detail = body.error;
			if (typeof body.error_description === 'string' && body.error_description !== '') {
				detail += `: ${body.error_description}`;
			}
		}
	} catch {
		// Keep the plain status line.
	}
	return `The ${label} failed (${detail}).`;
}

interface MeResponse {
	account: { id: string };
	active_role: string;
}

/** The one validation read: proves the token and yields account + role. */
async function readMe(
	instanceUrl: string,
	token: string,
	fetchImpl: typeof fetch
): Promise<MeResponse> {
	const me = await requestJson<MeResponse>(instanceUrl, '/Api/iam/me', { token, fetchImpl }).catch(
		(error) => {
			throw new LoginError(
				`The new session failed its validation read on ${instanceUrl}: ${errorMessage(error)}`
			);
		}
	);
	if (
		typeof me?.account?.id !== 'string' ||
		me.account.id === '' ||
		typeof me.active_role !== 'string' ||
		me.active_role === ''
	) {
		throw new LoginError('The instance did not return a usable session profile.');
	}
	return me;
}

/** The direct platform launcher for one browser URL. */
export function browserLaunch(
	url: string,
	platform: NodeJS.Platform = process.platform
): { command: string; args: string[] } {
	if (platform === 'darwin') {
		return { command: 'open', args: [url] };
	}
	if (platform === 'win32') {
		// Invoke the URL protocol handler directly. `cmd /c start` interprets
		// shell metacharacters in a server-supplied URL.
		return { command: 'rundll32', args: ['url.dll,FileProtocolHandler', url] };
	}
	return { command: 'xdg-open', args: [url] };
}

/** Opens the platform browser. Fails only when no helper exists at all. */
async function openBrowser(url: string): Promise<void> {
	const { command, args } = browserLaunch(url);
	await new Promise<void>((resolve, reject) => {
		const child = spawn(command, args, { stdio: 'ignore', detached: true });
		child.on('error', reject);
		child.on('spawn', () => {
			child.unref();
			resolve();
		});
	});
}

export interface LoginOptions {
	instanceUrl: string;
	fetchImpl?: typeof fetch;
	openBrowser?: (url: string) => Promise<void>;
	startServer?: () => Promise<CallbackHandle>;
}

/**
 * Runs the full loopback sign-in flow: client-info, PKCE, authorize URL,
 * browser round-trip, state check, token exchange, one validation read,
 * and stores the session for the instance.
 */
export async function login(options: LoginOptions): Promise<StoredSession> {
	const instanceUrl = options.instanceUrl;
	const fetchImpl = options.fetchImpl ?? fetch;

	const client = await resolveClientInfo(instanceUrl, fetchImpl);
	const { code_verifier, code_challenge } = createPkcePair();
	const state = randomBytes(16).toString('base64url');

	const server = await (options.startServer ?? startCallbackServer)();
	const authorizeUrl = buildAuthorizeUrl(instanceUrl, {
		clientId: client.client_id,
		redirectUri: server.redirectUri,
		codeChallenge: code_challenge,
		state
	});

	try {
		// Listen before the browser opens — a fast callback must not be lost.
		const callbackPromise = server.waitForCallback();
		// B-179: the URL is printed on every run. On a headless host the
		// opener may exist yet open nothing, so the URL on stderr is the
		// only door to sign in through — the wait must never be silent.
		console.error(`If the browser did not open, sign in through this URL:\n${authorizeUrl}`);
		try {
			await (options.openBrowser ?? openBrowser)(authorizeUrl);
		} catch {
			// A missing or broken browser helper must not block sign-in.
			console.error('Cannot open a browser automatically.');
		}

		const callback = await callbackPromise;
		if (callback.error !== undefined) {
			const detail = callback.error_description ? ` (${callback.error_description})` : '';
			throw new LoginError(`Authorization failed: ${callback.error}${detail}`);
		}
		if (callback.state !== state) {
			throw new LoginError('The sign-in callback carried a state that does not match the request.');
		}
		if (callback.code === undefined || callback.code === '') {
			throw new LoginError('The sign-in callback carried no authorization code.');
		}

		const issued = await exchangeCode(
			instanceUrl,
			{
				code: callback.code,
				redirectUri: server.redirectUri,
				clientId: client.client_id,
				codeVerifier: code_verifier
			},
			fetchImpl
		);

		return finishLogin(instanceUrl, client.client_id, issued, fetchImpl);
	} finally {
		server.close();
	}
}

/** Validates the fresh tokens once and stores the session for the instance. */
export async function finishLogin(
	instanceUrl: string,
	clientId: string,
	issued: TokenIssuance,
	fetchImpl: typeof fetch
): Promise<StoredSession> {
	const me = await readMe(instanceUrl, issued.access_token, fetchImpl);
	const session: StoredSession = {
		access_token: issued.access_token,
		refresh_token: issued.refresh_token,
		client_id: clientId,
		account: me.account.id,
		role: me.active_role,
		expires_at: new Date(Date.now() + issued.expires_in * 1000).toISOString()
	};
	writeSession(instanceUrl, session);
	return session;
}

// ── Device authorization grant (RFC 8628) ─────────────────────────────

/**
 * True when the run asked for the device flow — through `--device` or the
 * `FACET_LOGIN_FLOW=device` environment variable (for agent harnesses that
 * wrap the CLI).
 */
export function wantsDeviceFlow(flag: boolean | undefined): boolean {
	return flag === true || process.env['FACET_LOGIN_FLOW'] === 'device';
}

/** Accepts a device verification URL only on the instance's HTTPS origin. */
function deviceVerificationUrl(value: string, instanceUrl: string, field: string): string {
	let url: URL;
	try {
		url = new URL(value);
	} catch {
		throw new LoginError(`The device authorization endpoint returned an invalid ${field}.`);
	}
	const expectedOrigin = new URL(instanceUrl).origin;
	if (
		url.protocol !== 'https:' ||
		url.origin !== expectedOrigin ||
		url.username !== '' ||
		url.password !== ''
	) {
		throw new LoginError(
			`The device authorization endpoint returned a ${field} outside the expected HTTPS origin ${expectedOrigin}.`
		);
	}
	return url.toString();
}

/** What `POST /OAuth/device_authorization` answers (RFC 8628 §3.2). */
export interface DeviceAuthorization {
	device_code: string;
	user_code: string;
	verification_uri: string;
	verification_uri_complete: string;
	expires_in: number;
	interval: number;
}

/**
 * Starts a device sign-in: asks the instance for the device and user code
 * pair. Public endpoint — no session exists yet.
 */
export async function requestDeviceAuthorization(
	instanceUrl: string,
	clientId: string,
	fetchImpl: typeof fetch = fetch
): Promise<DeviceAuthorization> {
	let response: Response;
	try {
		response = await fetchImpl(new URL('/OAuth/device_authorization', instanceUrl), {
			method: 'POST',
			headers: { 'content-type': 'application/x-www-form-urlencoded' },
			body: new URLSearchParams({ client_id: clientId })
		});
	} catch (error) {
		throw new LoginError(
			`Cannot reach ${instanceUrl} to start the device sign-in: ${errorMessage(error)}`
		);
	}
	if (!response.ok) {
		throw new LoginError(await oauthFailure(response, 'device sign-in request'));
	}

	const payload = (await response.json().catch(() => null)) as Partial<DeviceAuthorization> | null;
	if (
		payload === null ||
		typeof payload.device_code !== 'string' ||
		payload.device_code === '' ||
		typeof payload.user_code !== 'string' ||
		payload.user_code === '' ||
		typeof payload.verification_uri !== 'string' ||
		typeof payload.verification_uri_complete !== 'string' ||
		typeof payload.expires_in !== 'number' ||
		payload.expires_in <= 0 ||
		typeof payload.interval !== 'number' ||
		payload.interval <= 0
	) {
		throw new LoginError('The device authorization endpoint returned an unusable response.');
	}
	return {
		device_code: payload.device_code,
		user_code: payload.user_code,
		verification_uri: deviceVerificationUrl(
			payload.verification_uri,
			instanceUrl,
			'verification_uri'
		),
		verification_uri_complete: deviceVerificationUrl(
			payload.verification_uri_complete,
			instanceUrl,
			'verification_uri_complete'
		),
		expires_in: payload.expires_in,
		interval: payload.interval
	};
}

/** Resolves the client registration and starts the device sign-in. */
export async function startDeviceLogin(
	instanceUrl: string,
	fetchImpl: typeof fetch = fetch
): Promise<{ clientId: string; device: DeviceAuthorization }> {
	const client = await resolveClientInfo(instanceUrl, fetchImpl);
	const device = await requestDeviceAuthorization(instanceUrl, client.client_id, fetchImpl);
	return { clientId: client.client_id, device };
}

/** Prints the sign-in instructions. Stderr by default — stdout stays parseable. */
export function printDeviceInstructions(
	device: DeviceAuthorization,
	log: (line: string) => void = (line) => console.error(line)
): void {
	log(`To sign in, open:  ${device.verification_uri_complete}`);
	log(`Or open ${device.verification_uri} and enter the code: ${device.user_code}`);
	const minutes = Math.max(1, Math.round(device.expires_in / 60));
	log(`The code expires in ${minutes} minutes.`);
}

/** One poll of the token endpoint for the device grant. */
export type DevicePollOutcome =
	| { kind: 'approved'; issued: TokenIssuance }
	| { kind: 'pending' }
	| { kind: 'slow_down' }
	| { kind: 'denied' }
	| { kind: 'expired' };

const DEVICE_GRANT = 'urn:ietf:params:oauth:grant-type:device_code';

/**
 * Polls the token endpoint once. The RFC 8628 control errors
 * (`authorization_pending`, `slow_down`, `access_denied`, `expired_token`)
 * come back as outcomes; any other failure raises.
 */
export async function pollDeviceToken(
	instanceUrl: string,
	params: { deviceCode: string; clientId: string },
	fetchImpl: typeof fetch = fetch
): Promise<DevicePollOutcome> {
	let response: Response;
	try {
		response = await fetchImpl(new URL('/OAuth/token', instanceUrl), {
			method: 'POST',
			headers: { 'content-type': 'application/x-www-form-urlencoded' },
			body: new URLSearchParams({
				grant_type: DEVICE_GRANT,
				device_code: params.deviceCode,
				client_id: params.clientId
			})
		});
	} catch (error) {
		throw new LoginError(`Cannot reach ${instanceUrl} to poll the sign-in: ${errorMessage(error)}`);
	}
	if (response.ok) {
		return { kind: 'approved', issued: await parseIssuance(response) };
	}

	let errorName = '';
	try {
		const body = (await response.json()) as { error?: unknown };
		if (typeof body.error === 'string') {
			errorName = body.error;
		}
	} catch {
		// Fall through to the failure branch below.
	}
	switch (errorName) {
		case 'authorization_pending':
			return { kind: 'pending' };
		case 'slow_down':
			return { kind: 'slow_down' };
		case 'access_denied':
			return { kind: 'denied' };
		case 'expired_token':
			return { kind: 'expired' };
		default:
			throw new LoginError(await oauthFailure(response, 'device sign-in'));
	}
}

export interface AwaitDeviceParams {
	deviceCode: string;
	clientId: string;
	/** Seconds between polls; `slow_down` raises it by 5. */
	intervalS: number;
	/** Wall-clock ms instant the device code expires. */
	expiresAtMs: number;
}

export interface AwaitDeviceOptions {
	fetchImpl?: typeof fetch;
	/** Test seam. */
	sleep?: (ms: number) => Promise<void>;
	/** Wall-clock ms deadline; default: the code's expiry. */
	deadlineMs?: number;
}

export type AwaitDeviceOutcome =
	| { kind: 'approved'; issued: TokenIssuance }
	| { kind: 'denied' }
	| { kind: 'expired' }
	| { kind: 'timeout' };

/** Waits for one wall-clock ms. Injectable so tests never really wait. */
function defaultSleep(ms: number): Promise<void> {
	return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Polls until approval, denial, expiry, or the caller's deadline. A
 * `slow_down` answer widens the interval by 5 s (RFC 8628 §3.5).
 */
export async function awaitDeviceApproval(
	instanceUrl: string,
	params: AwaitDeviceParams,
	options: AwaitDeviceOptions = {}
): Promise<AwaitDeviceOutcome> {
	const fetchImpl = options.fetchImpl ?? fetch;
	const sleep = options.sleep ?? defaultSleep;
	const deadline = options.deadlineMs ?? params.expiresAtMs;
	let intervalMs = params.intervalS * 1000;

	for (;;) {
		const remaining = deadline - Date.now();
		if (remaining <= 0) {
			return { kind: 'timeout' };
		}
		await sleep(Math.min(intervalMs, remaining));
		const outcome = await pollDeviceToken(
			instanceUrl,
			{ deviceCode: params.deviceCode, clientId: params.clientId },
			fetchImpl
		);
		switch (outcome.kind) {
			case 'approved':
				return { kind: 'approved', issued: outcome.issued };
			case 'denied':
				return { kind: 'denied' };
			case 'expired':
				return { kind: 'expired' };
			case 'slow_down':
				intervalMs += 5_000;
				break;
			case 'pending':
				break;
		}
	}
}

/** Raised when a `--resume` run is still waiting for the human's approval. */
export class DevicePendingError extends Error {
	constructor() {
		super('Still waiting for approval. Run the same command again.');
		this.name = 'DevicePendingError';
	}
}

export interface LoginDeviceOptions {
	instanceUrl: string;
	fetchImpl?: typeof fetch;
	openBrowser?: (url: string) => Promise<void>;
	sleep?: (ms: number) => Promise<void>;
	/** Where the instructions go; stderr by default. */
	log?: (line: string) => void;
}

/**
 * Runs the blocking device sign-in: start, print the instructions, try to
 * open the verification URL, and poll until the human decides. A broken
 * browser helper never blocks the flow — the printed URL is the door.
 */
export async function loginDevice(options: LoginDeviceOptions): Promise<StoredSession> {
	const instanceUrl = options.instanceUrl;
	const fetchImpl = options.fetchImpl ?? fetch;
	const log = options.log ?? ((line: string) => console.error(line));

	const { clientId, device } = await startDeviceLogin(instanceUrl, fetchImpl);
	printDeviceInstructions(device, log);
	try {
		await (options.openBrowser ?? openBrowser)(device.verification_uri_complete);
	} catch {
		log('Cannot open a browser automatically.');
	}

	const outcome = await awaitDeviceApproval(
		instanceUrl,
		{
			deviceCode: device.device_code,
			clientId,
			intervalS: device.interval,
			expiresAtMs: Date.now() + device.expires_in * 1000
		},
		{ fetchImpl, sleep: options.sleep }
	);
	return deviceSession(instanceUrl, clientId, outcome, fetchImpl);
}

/** Turns a poll outcome into a stored session, or raises the matching error. */
export async function deviceSession(
	instanceUrl: string,
	clientId: string,
	outcome: AwaitDeviceOutcome,
	fetchImpl: typeof fetch = fetch
): Promise<StoredSession> {
	if (outcome.kind === 'timeout' || outcome.kind === 'expired') {
		throw new LoginError(
			'The sign-in code expired before approval. Start again with "facet-cli connect --device".'
		);
	}
	if (outcome.kind === 'denied') {
		throw new LoginError('The sign-in request was denied on the approval page.');
	}
	return finishLogin(instanceUrl, clientId, outcome.issued, fetchImpl);
}
