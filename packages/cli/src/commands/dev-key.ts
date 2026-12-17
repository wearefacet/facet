// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { requestJson } from '../api.js';
import { readStoredKey, writeStoredKey, type StoredKey } from '../keyfile.js';
import { loadContext } from './context.js';
import { SetupError } from './setup-dev.js';

/**
 * Mints the dev API key without a browser. The dev seed creates one known
 * admin (`admin@example.tld` / `iam.Roles.admin`), and `dev:install` already
 * shells into the backend container — so the key comes from the container's
 * own `facet keys:create` command instead of the OAuth consent flow. This
 * keeps an agent (a sandbox, a container, an SSH session) on a local dev
 * stack fully unattended. A production instance never takes this path: it
 * has no dev seed and no known admin — use `facet-cli connect` there.
 */

/** The admin account the dev seed creates (`IAM::Seed.seed_dev_admin`). */
export const DEV_ADMIN_EMAIL = 'admin@example.tld';

/** The role the dev seed pins to that admin. */
export const DEV_ADMIN_ROLE = 'iam.Roles.admin';

/** The name every dev key carries, so the key list reads clearly. */
const DEV_KEY_NAME = 'facet-cli';

/** The hint one API-key step prints, once, at the end of the run. */
export const REMOTE_HINT = 'Remote instances: facet-cli connect --device.';

/**
 * Runs one command and captures its output; injectable so tests never spawn.
 * Unlike `Runner` (which inherits stdio), the key mint needs the container's
 * stdout to read the JSON answer.
 */
export type CaptureRunner = (
	command: string,
	args: string[],
	cwd: string
) => { code: number; stdout: string; stderr: string };

export const defaultCaptureRunner: CaptureRunner = (command, args, cwd) => {
	const result = spawnSync(command, args, { cwd, encoding: 'utf8' });
	if (result.error !== undefined) {
		throw new SetupError(`Could not run "${command}": ${result.error.message}`);
	}
	return { code: result.status ?? 1, stdout: result.stdout ?? '', stderr: result.stderr ?? '' };
};

export interface MintDevKeyOptions {
	/** The stack folder. */
	root: string;
	/** The instance URL the key file keys the key under. */
	instanceUrl: string;
	/** Mint even when the stored key still works. */
	force?: boolean;
	/** Role for the key (qualified id or bare name); default: the dev admin role. */
	role?: string;
	/** Test seam. */
	runner?: CaptureRunner;
	/** Test seam for the stored-key check. */
	fetchImpl?: typeof fetch;
}

export interface DevKeyOptions {
	/** Folder holding the stack; defaults to the current directory. */
	dir?: string;
	/** Mint a new key even when the stored one still works. */
	force?: boolean;
	/** Role to pin the key to (the dev admin must hold it). */
	role?: string;
	/** Test seam. */
	runner?: CaptureRunner;
	/** Test seam for the stored-key check. */
	fetchImpl?: typeof fetch;
}

/**
 * The `dev:key` command: mints (or re-mints with `--force`) the dev key for
 * an existing, running stack. Fails when the folder holds no dev stack or
 * the stack is down.
 */
export async function runDevKey(options: DevKeyOptions = {}): Promise<void> {
	const root = path.resolve(options.dir ?? process.cwd());
	const { instanceUrl } = loadStackContext(root);
	await mintDevKey({
		root,
		instanceUrl,
		force: options.force,
		role: options.role,
		runner: options.runner,
		fetchImpl: options.fetchImpl
	});
}

/**
 * The shared mint behind `dev:install` and `dev:key`. Keeps a stored key
 * that still works (unless `--force` or a role override), else mints a new
 * one in the backend container and stores it in `.facet.local.json`.
 */
export async function mintDevKey(options: MintDevKeyOptions): Promise<void> {
	const runner = options.runner ?? defaultCaptureRunner;
	const root = options.root;

	requireDevStack(root);
	requireRunningStack(root, runner);

	const role = options.role ?? DEV_ADMIN_ROLE;
	if (options.force !== true && options.role === undefined) {
		const stored = readStoredKey(root, options.instanceUrl);
		if (
			stored !== undefined &&
			(await keyWorks(options.instanceUrl, stored.key, options.fetchImpl))
		) {
			console.log(`Kept the stored API key ${stored.display_prefix}.`);
			console.log(REMOTE_HINT);
			return;
		}
	}

	const minted = runner(
		'docker',
		[
			'compose',
			'run',
			'--rm',
			'-T',
			'backend',
			'keys:create',
			DEV_ADMIN_EMAIL,
			'--role',
			role,
			'--name',
			DEV_KEY_NAME,
			'--json'
		],
		root
	);
	if (minted.code !== 0) {
		const detail = [minted.stderr.trim(), minted.stdout.trim()].find((text) => text !== '');
		throw new SetupError(
			`keys:create failed with exit code ${minted.code}.${detail ? ` Last output: ${detail}` : ''}`
		);
	}

	const created = parseMinted(minted.stdout);
	const stored: StoredKey = {
		key: created.key,
		id: created.id,
		display_prefix: created.display_prefix,
		role: created.role,
		...(created.expires_at !== undefined ? { expires_at: created.expires_at } : {})
	};
	writeStoredKey(root, options.instanceUrl, stored);
	console.log(`Issued the dev API key ${created.display_prefix} (role ${created.role}).`);
	console.log(REMOTE_HINT);
}

/** Refuses a folder that holds no dev stack. */
function requireDevStack(root: string): void {
	if (!existsSync(path.join(root, '.facet-stack.json'))) {
		throw new SetupError(
			`No dev stack in ${root} (.facet-stack.json is missing). Run "facet-cli dev:install" first.`
		);
	}
}

/** Refuses a stack whose containers are not up. */
function requireRunningStack(root: string, runner: CaptureRunner): void {
	const probe = runner('docker', ['compose', 'ps', '--quiet'], root);
	if (probe.code !== 0 || probe.stdout.trim() === '') {
		throw new SetupError(
			'The dev stack is not running. Start it with "facet-cli dev:install" or "docker compose up -d --wait".'
		);
	}
}

/** Loads the instance URL from the stack's facet.config.json. */
function loadStackContext(root: string): { instanceUrl: string } {
	return loadContext(root);
}

/** True when the stored key still answers an authenticated /me. */
async function keyWorks(
	instanceUrl: string,
	key: string,
	fetchImpl?: typeof fetch
): Promise<boolean> {
	try {
		await requestJson(instanceUrl, '/Api/iam/me', { token: key, fetchImpl });
		return true;
	} catch {
		return false;
	}
}

/** The JSON object `keys:create --json` prints. */
interface MintedKey {
	key: string;
	id: string;
	display_prefix: string;
	role: string;
	expires_at?: string;
}

/**
 * Reads the mint answer out of the container output. Docker Compose may
 * print its own lines around the JSON, so the reader walks the lines from
 * the end and takes the last one that parses to an object with a raw key.
 */
function parseMinted(stdout: string): MintedKey {
	const lines = stdout.split('\n');
	for (let i = lines.length - 1; i >= 0; i--) {
		const line = (lines[i] ?? '').trim();
		if (line === '') {
			continue;
		}
		let parsed: unknown;
		try {
			parsed = JSON.parse(line);
		} catch {
			continue;
		}
		if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
			continue;
		}
		const doc = parsed as Record<string, unknown>;
		if (typeof doc['key'] !== 'string' || !doc['key'].startsWith('fct_')) {
			continue;
		}
		if (typeof doc['id'] !== 'string' || doc['id'] === '') {
			throw new SetupError('keys:create printed a key without its row id.');
		}
		return {
			key: doc['key'],
			id: doc['id'],
			display_prefix:
				typeof doc['display_prefix'] === 'string' && doc['display_prefix'] !== ''
					? doc['display_prefix']
					: doc['key'].slice(0, 10),
			role: typeof doc['role'] === 'string' && doc['role'] !== '' ? doc['role'] : DEV_ADMIN_ROLE,
			expires_at: typeof doc['expires_at'] === 'string' ? doc['expires_at'] : undefined
		};
	}
	throw new SetupError('keys:create printed no API key. Check the stack output for the failure.');
}
