// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { existsSync } from 'node:fs';
import { createApi } from '../api.js';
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
import {
	readPendingDevice,
	removePendingDevice,
	writePendingDevice
} from '../auth.js';
import { ConfigError, configPath } from '../config.js';
import { writeStoredKey, type StoredKey } from '../keyfile.js';
import { confirm, loadContext, prompt, type PromptFn } from './context.js';

/** Name given to every key the CLI issues, so the account's key list reads clearly. */
export const API_KEY_NAME = 'facet-cli';

export interface ConnectOptions {
	promptFn?: PromptFn;
	/**
	 * Role to pin the key to, as a qualified id or a bare name (`editor`).
	 * Defaults to the session's active role.
	 */
	role?: string;
	/** Store the key without asking. Off by default. */
	yes?: boolean;
	/** Sign in only; never ask about a key. */
	noKey?: boolean;
	/** Instance URL for a folder without facet.config.json. */
	url?: string;
	/** Name stamped on the issued key; defaults to `facet-cli`. */
	name?: string;
	/** Print one JSON object instead of text lines. Never prints the raw key. */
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
	/** Test seam: replaces the API client factory. */
	apiFactory?: typeof createApi;
	/** Test seams for the device flow. */
	startDevice?: typeof startDeviceLogin;
	awaitDevice?: typeof awaitDeviceApproval;
	finishDevice?: typeof deviceSession;
	deviceLogin?: typeof loginDevice;
	sleep?: (ms: number) => Promise<void>;
	fetchImpl?: typeof fetch;
}

/** What `--json` prints on success. The raw key never travels here. */
export interface ConnectJsonResult {
	instance: string;
	account: string;
	role: string;
	key_id: string;
	display_prefix: string;
	expires_at: string | null;
	stored: string;
}

/** The skip message both the decline path and `--no-key` print. */
const SKIPPED_MESSAGE =
	'Left no API key. Run "facet-cli apikey" after "facet-cli connect" to issue one.';

/**
 * Signs in to one instance and, on request, issues a user-owned API key
 * pinned to the signed-in account and its active role. The key lands in
 * `.facet.local.json` next to `facet.config.json` — per folder, so several
 * Facet setups can live side by side. The raw token prints once; only its
 * display prefix stays visible.
 *
 * A key is refused (`422`) when the role is not assigned to the account or
 * its `connectivity` excludes the `api` channel. The instance's message
 * carries the remedy; the command prints it and exits failing.
 *
 * Non-interactive runs answer every question with flags: `--url` names the
 * instance, and `--yes` / `--no-key` decide the key question. A question
 * that reaches a non-terminal stdin raises `PromptError` (exit code 2) —
 * the run never ends silently without the key.
 */
export async function runConnect(
	root: string,
	targetName?: string,
	options: ConnectOptions = {}
): Promise<void> {
	if (options.yes === true && options.noKey === true) {
		throw new ConfigError('--yes and --no-key cannot be combined.');
	}

	const instanceUrl = await resolveInstanceUrl(root, targetName, options);

	if (wantsDeviceFlow(options.device)) {
		validateDeviceFlags(options);
		if (options.noWait === true) {
			await startNoWait(instanceUrl, options);
			return;
		}
		const session = options.resume === true
			? await resumeDeviceSignIn(instanceUrl, options)
			: await (options.deviceLogin ?? loginDevice)({
					instanceUrl,
					fetchImpl: options.fetchImpl,
					sleep: options.sleep
				});
		return afterSignIn(root, instanceUrl, session, options);
	}
	requireDeviceForFlags(options);

	const session = await (options.login ?? loginFlow)({ instanceUrl });
	return afterSignIn(root, instanceUrl, session, options);
	}

	/** Prints the signed-in line and runs the key step. Shared by every sign-in path. */
	async function afterSignIn(
		root: string,
		instanceUrl: string,
		session: StoredSession,
		options: ConnectOptions
	): Promise<void> {
		console.log(`Signed in to ${instanceUrl} as account ${session.account} (role ${session.role}).`);

		if (options.noKey === true) {
			console.log(SKIPPED_MESSAGE);
			return;
		}
		if (options.yes !== true) {
			const store = await confirm(
				'Store an API key for this project?',
				options.promptFn ?? prompt,
				'Pass --yes or --no-key.'
			);
			if (!store) {
				console.log(SKIPPED_MESSAGE);
				return;
			}
		}

		const api = (options.apiFactory ?? createApi)(instanceUrl);
		const me = await api.me();
		const role = qualifyRole(options.role ?? me.active_role);
		const created = await api.createApiKey(options.name ?? API_KEY_NAME, role);

		const stored: StoredKey = {
			key: created.key,
			id: created.id,
			display_prefix: created.display_prefix,
			role,
			...(created.expires_at !== null ? { expires_at: created.expires_at } : {})
		};
		writeStoredKey(root, instanceUrl, stored);

		if (options.json === true) {
			const result: ConnectJsonResult = {
				instance: instanceUrl,
				account: session.account,
				role,
				key_id: created.id,
				display_prefix: created.display_prefix,
				expires_at: created.expires_at,
				stored: '.facet.local.json'
			};
			console.log(JSON.stringify(result));
			return;
		}
		console.log(`Issued API key ${created.display_prefix} (role ${role}).`);
		console.log(
			`Stored it in .facet.local.json. Use it with: Authorization: Bearer $(facet-cli apikey)`
		);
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
		if (
			options.noWait === true ||
			options.resume === true ||
			options.timeout !== undefined
		) {
			throw new ConfigError('--no-wait, --resume and --timeout need --device.');
		}
	}

/** `editor` becomes `iam.Roles.editor`; a qualified id passes through. */
export function qualifyRole(role: string): string {
	return role.startsWith('iam.Roles.') ? role : `iam.Roles.${role}`;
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
	console.log('Started the device sign-in. After approving, run: facet-cli connect --device --resume --yes');
}

/**
 * The `--resume` step: waits for the human's approval of the pending
 * sign-in, then completes the session. A timeout leaves the pending state
 * in place — the same command continues the wait.
 */
async function resumeDeviceSignIn(instanceUrl: string, options: ConnectOptions): Promise<StoredSession> {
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
	return (options.finishDevice ?? deviceSession)(instanceUrl, pending.client_id, outcome, options.fetchImpl);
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
