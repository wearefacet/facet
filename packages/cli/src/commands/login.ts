// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { existsSync } from 'node:fs';
import { loadContext, prompt, type PromptFn } from './context.js';
import {
	DevicePendingError,
	deviceSession,
	awaitDeviceApproval,
	login as loginFlow,
	loginDevice,
	printDeviceInstructions,
	startDeviceLogin,
	wantsDeviceFlow
} from '../login.js';
import {
	readPendingDevice,
	removePendingDevice,
	writePendingDevice,
	type StoredSession
} from '../auth.js';
import { ConfigError, configPath } from '../config.js';

export interface LoginOptions {
	promptFn?: PromptFn;
	/** Test seam: replaces the interactive OAuth flow. */
	flow?: (input: { instanceUrl: string }) => Promise<StoredSession>;
	/** Sign in with the device code flow (for agents and remote hosts). */
	device?: boolean;
	/** Print the sign-in URL and exit; the human approves, then `--resume`. */
	noWait?: boolean;
	/** Finish a sign-in started with `--no-wait`. */
	resume?: boolean;
	/** How long `--resume` waits for approval, in seconds. Default: time left. */
	timeout?: number;
	/** Test seams for the device flow. */
	startDevice?: typeof startDeviceLogin;
	awaitDevice?: typeof awaitDeviceApproval;
	finishDevice?: typeof deviceSession;
	deviceLogin?: typeof loginDevice;
	sleep?: (ms: number) => Promise<void>;
	fetchImpl?: typeof fetch;
}

/**
 * Signs in to one instance and stores the session. The instance comes from
 * `--target` or `defaultTarget` when a config exists; without a config the
 * command asks for the URL. `--device` runs the device code flow: the sign-in
 * URL prints here, the human approves on any browser, and no network path
 * from that browser to this host is needed.
 */
export async function runLogin(
	root: string,
	targetName: string | undefined,
	options: LoginOptions = {}
): Promise<void> {
	const instanceUrl = await resolveInstanceUrl(root, targetName, options.promptFn ?? prompt);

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
		console.log(
			`Signed in to ${instanceUrl} as account ${session.account} (role ${session.role}).`
		);
		return;
	}
	requireDeviceForFlags(options);

	const session = await (options.flow ?? loginFlow)({ instanceUrl });
	console.log(`Signed in to ${instanceUrl} as account ${session.account} (role ${session.role}).`);
}

/** Refuses device-flag combinations that cannot work. */
function validateDeviceFlags(options: LoginOptions): void {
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
function requireDeviceForFlags(options: LoginOptions): void {
	if (options.noWait === true || options.resume === true || options.timeout !== undefined) {
		throw new ConfigError('--no-wait, --resume and --timeout need --device.');
	}
}

/** The `--no-wait` step: start the sign-in, save its state, print the URL, leave. */
async function startNoWait(instanceUrl: string, options: LoginOptions): Promise<void> {
	const start = await (options.startDevice ?? startDeviceLogin)(instanceUrl, options.fetchImpl);
	const expiresAt = new Date(Date.now() + start.device.expires_in * 1000).toISOString();
	writePendingDevice(instanceUrl, {
		device_code: start.device.device_code,
		client_id: start.clientId,
		interval: start.device.interval,
		expires_at: expiresAt
	});
	printDeviceInstructions(start.device);
	console.log(
		'Started the device sign-in. After approving, run: facet-cli login --device --resume'
	);
}

/** The `--resume` step: wait for the approval, then complete the session. */
async function resumeDeviceSignIn(
	instanceUrl: string,
	options: LoginOptions
): Promise<StoredSession> {
	const pending = readPendingDevice(instanceUrl);
	if (pending === undefined) {
		throw new ConfigError(
			`No device sign-in is waiting for ${instanceUrl}. Start one with "facet-cli login --device --no-wait".`
		);
	}
	const expiresMs = Date.parse(pending.expires_at);
	if (Number.isNaN(expiresMs) || expiresMs <= Date.now()) {
		removePendingDevice(instanceUrl);
		throw new ConfigError(
			'The pending sign-in code has expired. Start again with "facet-cli login --device --no-wait".'
		);
	}
	const deadlineMs =
		options.timeout !== undefined ? Date.now() + options.timeout * 1000 : expiresMs;

	const outcome = await (options.awaitDevice ?? awaitDeviceApproval)(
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

async function resolveInstanceUrl(
	root: string,
	targetName: string | undefined,
	ask: PromptFn
): Promise<string> {
	if (existsSync(configPath(root))) {
		const { instanceUrl, target } = loadContext(root, targetName);
		console.log(`Signing in to ${instanceUrl} (target "${target.name}").`);
		return instanceUrl;
	}
	if (targetName !== undefined) {
		throw new ConfigError(`No facet.config.json in ${root}, so no target "${targetName}" exists.`);
	}
	for (;;) {
		const answer = await ask('Instance URL');
		if (answer !== '') {
			return answer;
		}
		console.error(`A value is required.`);
	}
}
