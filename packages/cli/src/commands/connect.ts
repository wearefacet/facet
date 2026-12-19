// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { existsSync } from 'node:fs';
import {
	awaitDeviceApproval,
	DevicePendingError,
	deviceSession,
	login as loginFlow,
	loginDevice,
	printDeviceInstructions,
	startDeviceLogin,
	wantsDeviceFlow,
	type AwaitDeviceOutcome
} from '../login.js';
import type { StoredSession } from '../auth.js';
import { readPendingDevice, removePendingDevice, writePendingDevice } from '../auth.js';
import { ConfigError, configPath } from '../config.js';
import { apiKeysSettingsUrl } from '../util.js';
import { loadContext, prompt, type PromptFn } from './context.js';

export interface ConnectOptions {
	promptFn?: PromptFn;
	/** Instance URL for a folder without facet.config.json. */
	url?: string;
	/** Print one JSON object instead of text lines. */
	json?: boolean;
	/** Sign in with the device code flow (for agents and remote hosts). */
	device?: boolean;
	/** Print the sign-in URL and exit; the human approves, then `--resume`. */
	noWait?: boolean;
	/** Finish a sign-in started with `--no-wait`. */
	resume?: boolean;
	/** How long `--resume` waits for approval, in seconds. Default: time left. */
	timeout?: number;
	/** Test seam: replaces the interactive OAuth flow. */
	login?: (input: { instanceUrl: string }) => Promise<StoredSession>;
	/** Test seams for the device flow. */
	startDevice?: typeof startDeviceLogin;
	awaitDevice?: typeof awaitDeviceApproval;
	finishDevice?: typeof deviceSession;
	deviceLogin?: typeof loginDevice;
	sleep?: (ms: number) => Promise<void>;
	fetchImpl?: typeof fetch;
}

/** What `--json` prints after sign-in. The raw key never travels here. */
export interface ConnectJsonResult {
	instance: string;
	account: string;
	role: string;
	api_keys_url: string;
	next: string;
}

/**
 * Signs in to one instance and stores the session, then prints how to create
 * and store a project API key. The CLI signs in through the `facet-cli` OAuth
 * app, so the session is app-scoped. The backend refuses app-scoped
 * credentials on the self-service key routes (`POST /Api/iam/keys` answers
 * 403), so an app can never mint an unscoped key. This command therefore
 * never issues a key: the user creates one in the web UI (Settings → API
 * keys) and stores it with `facet-cli apikey --set`.
 *
 * Non-interactive runs pass the instance with `--url` when the folder holds
 * no facet.config.json. A prompt that reaches a non-terminal stdin raises
 * `PromptError` (exit code 2).
 */
export async function runConnect(
	root: string,
	targetName?: string,
	options: ConnectOptions = {}
): Promise<void> {
	const instanceUrl = await resolveInstanceUrl(root, targetName, options);

	if (wantsDeviceFlow(options.device)) {
		validateDeviceFlags(options);
		if (options.noWait === true) {
			await startNoWait(instanceUrl, options);
			return;
		}
		const session =
			options.resume === true
				? await resumeDeviceSignIn(instanceUrl, options)
				: await (options.deviceLogin ?? loginDevice)({
						instanceUrl,
						fetchImpl: options.fetchImpl,
						sleep: options.sleep
					});
		afterSignIn(root, instanceUrl, targetName, session, options);
		return;
	}
	requireDeviceForFlags(options);

	const session = await (options.login ?? loginFlow)({ instanceUrl });
	afterSignIn(root, instanceUrl, targetName, session, options);
}

/** Prints the sign-in result and the API-key instructions. Shared by every sign-in path. */
function afterSignIn(
	root: string,
	instanceUrl: string,
	targetName: string | undefined,
	session: StoredSession,
	options: ConnectOptions
): void {
	const apiKeysUrl = apiKeysSettingsUrl(instanceUrl);
	const apikeyCommand =
		targetName !== undefined
			? `facet-cli apikey --set - --target ${targetName}`
			: 'facet-cli apikey --set -';
	const hasConfig = existsSync(configPath(root));
	const next = hasConfig ? apikeyCommand : `facet-cli init && ${apikeyCommand}`;

	if (options.json === true) {
		const result: ConnectJsonResult = {
			instance: instanceUrl,
			account: session.account,
			role: session.role,
			api_keys_url: apiKeysUrl,
			next
		};
		console.log(JSON.stringify(result));
		return;
	}

	console.log(`Signed in to ${instanceUrl} as account ${session.account} (role ${session.role}).`);
	console.log('The CLI sign-in is app-scoped and cannot issue API keys.');
	console.log('Create a user-owned API key in the web UI:');
	console.log(`  ${apiKeysUrl}`);
	if (!hasConfig) {
		console.log('Run "facet-cli init" first so the CLI finds the target.');
	}
	console.log('Then store the key in this folder with:');
	console.log(`  ${apikeyCommand}`);
}

/** Refuses device-flag combinations that cannot work. */
function validateDeviceFlags(options: ConnectOptions): void {
	if (options.noWait === true && options.resume === true) {
		throw new ConfigError('--no-wait and --resume cannot be combined.');
	}
	if (options.timeout !== undefined && options.resume !== true) {
		throw new ConfigError('--timeout belongs to --resume.');
	}
	if (
		options.timeout !== undefined &&
		(!Number.isFinite(options.timeout) || options.timeout <= 0)
	) {
		throw new ConfigError('--timeout needs a positive number of seconds.');
	}
}

/** The device-only flags are meaningless on the loopback path. */
function requireDeviceForFlags(options: ConnectOptions): void {
	if (options.noWait === true || options.resume === true || options.timeout !== undefined) {
		throw new ConfigError('--no-wait, --resume and --timeout need --device.');
	}
}

/**
 * The `--no-wait` step: start the device sign-in, save its state, print the
 * instructions, and leave. The human approves in any browser — no network
 * path from that browser to this host is needed. The next step is
 * `facet-cli connect --device --resume`.
 */
async function startNoWait(instanceUrl: string, options: ConnectOptions): Promise<void> {
	const start = await (options.startDevice ?? startDeviceLogin)(instanceUrl, options.fetchImpl);
	const expiresAt = new Date(Date.now() + start.device.expires_in * 1000).toISOString();
	writePendingDevice(instanceUrl, {
		device_code: start.device.device_code,
		client_id: start.clientId,
		interval: start.device.interval,
		expires_at: expiresAt
	});
	printDeviceInstructions(start.device);
	if (options.json === true) {
		console.log(
			JSON.stringify({
				verification_uri: start.device.verification_uri,
				verification_uri_complete: start.device.verification_uri_complete,
				user_code: start.device.user_code,
				expires_at: expiresAt
			})
		);
		return;
	}
	console.log(
		'Started the device sign-in. After approving, run: facet-cli connect --device --resume'
	);
}

/**
 * The `--resume` step: waits for the human's approval of the pending
 * sign-in, then completes the session. A timeout leaves the pending state
 * in place — the same command continues the wait.
 */
async function resumeDeviceSignIn(
	instanceUrl: string,
	options: ConnectOptions
): Promise<StoredSession> {
	const pending = readPendingDevice(instanceUrl);
	if (pending === undefined) {
		throw new ConfigError(
			`No device sign-in is waiting for ${instanceUrl}. Start one with "facet-cli connect --device --no-wait".`
		);
	}
	const expiresMs = Date.parse(pending.expires_at);
	if (Number.isNaN(expiresMs) || expiresMs <= Date.now()) {
		removePendingDevice(instanceUrl);
		throw new ConfigError(
			'The pending sign-in code has expired. Start again with "facet-cli connect --device --no-wait".'
		);
	}
	const deadlineMs =
		options.timeout !== undefined ? Date.now() + options.timeout * 1000 : expiresMs;

	const outcome: AwaitDeviceOutcome = await (options.awaitDevice ?? awaitDeviceApproval)(
		instanceUrl,
		{
			deviceCode: pending.device_code,
			clientId: pending.client_id,
			intervalS: pending.interval,
			expiresAtMs: expiresMs
		},
		{ fetchImpl: options.fetchImpl, sleep: options.sleep, deadlineMs }
	);
	if (outcome.kind === 'timeout') {
		// The code may still be approved — keep the pending state.
		throw new DevicePendingError();
	}
	removePendingDevice(instanceUrl);
	return (options.finishDevice ?? deviceSession)(
		instanceUrl,
		pending.client_id,
		outcome,
		options.fetchImpl
	);
}

/** Resolves the instance URL: `--url`, then the configured target, then a prompt. */
async function resolveInstanceUrl(
	root: string,
	targetName: string | undefined,
	options: ConnectOptions
): Promise<string> {
	const hasConfig = existsSync(configPath(root));
	if (options.url !== undefined) {
		if (hasConfig) {
			throw new ConfigError(
				'--url names the instance directly, but this folder already has a facet.config.json. ' +
					'Remove --url, or pass --target <name> to pick a configured target.'
			);
		}
		if (options.url.trim() === '') {
			throw new ConfigError('--url needs a value.');
		}
		return options.url;
	}
	if (hasConfig) {
		const { instanceUrl } = loadContext(root, targetName);
		return instanceUrl;
	}
	if (targetName !== undefined) {
		throw new ConfigError(`No facet.config.json in ${root}, so no target "${targetName}" exists.`);
	}
	const ask = options.promptFn ?? prompt;
	for (;;) {
		const answer = await ask('Facet URL', undefined, 'Pass --url <url>.');
		if (answer !== '') {
			return answer;
		}
		console.error('A value is required.');
	}
}
