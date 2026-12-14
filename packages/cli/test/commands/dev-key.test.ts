// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
	mintDevKey,
	runDevKey,
	type CaptureRunner
} from '../../src/commands/dev-key.js';
import { writeStoredKey } from '../../src/keyfile.js';

const INSTANCE = 'https://facet.localhost:3443';

let root: string;
const logs: string[] = [];

/** A mint answer as `keys:create --json` prints it. */
function mintJson(key = 'fct_ABCDEFGHIJKLMNO'): string {
	return `${JSON.stringify({
		id: 'key_row_1',
		key,
		display_prefix: key.slice(0, 10),
		role: 'iam.Roles.admin',
		expires_at: null
	})}\n`;
}

/** A capture runner for an up stack: `ps` answers one container, the mint answers JSON. */
function mintRunner(stdout = mintJson()): { runner: CaptureRunner; mintCalls: string[][] } {
	const mintCalls: string[][] = [];
	const runner: CaptureRunner = (_cmd, args) => {
		if (args.includes('ps')) {
			return { code: 0, stdout: 'container1\n', stderr: '' };
		}
		if (args.includes('keys:create')) {
			mintCalls.push(args);
			return { code: 0, stdout, stderr: '' };
		}
		return { code: 0, stdout: '', stderr: '' };
	};
	return { runner, mintCalls };
}

/** A fetch stub for the stored-key check: 200 keeps, 401 re-mints. */
function meFetcher(status: number): typeof fetch {
	return (async () => new Response('{}', { status })) as unknown as typeof fetch;
}

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-dev-key-'));
	logs.length = 0;
	vi.spyOn(console, 'log').mockImplementation((message) => logs.push(message));
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	vi.restoreAllMocks();
});

function makeStack(): void {
	writeFileSync(path.join(root, '.facet-stack.json'), '{}\n');
}

describe('mintDevKey', () => {
	it('mints through the backend container and stores the key', async () => {
		makeStack();
		const { runner, mintCalls } = mintRunner();

		await mintDevKey({ root, instanceUrl: INSTANCE, runner });

		expect(mintCalls).toHaveLength(1);
		const args = mintCalls[0];
		expect(args.slice(args.indexOf('keys:create'))).toEqual([
			'keys:create',
			'admin@example.tld',
			'--role',
			'iam.Roles.admin',
			'--name',
			'facet-cli',
			'--json'
		]);
		const stored = JSON.parse(readFileSync(path.join(root, '.facet.local.json'), 'utf8'));
		expect(stored.apiKeys[INSTANCE]).toMatchObject({
			key: 'fct_ABCDEFGHIJKLMNO',
			id: 'key_row_1',
			display_prefix: 'fct_ABCDEF',
			role: 'iam.Roles.admin'
		});
		expect(logs.join('\n')).toContain('Issued the dev API key fct_ABCDEF (role iam.Roles.admin).');
		expect(logs.join('\n')).toContain('Remote instances: facet-cli connect --device.');
	});

	it('keeps a stored key that still works', async () => {
		makeStack();
		const { runner, mintCalls } = mintRunner();
		writeStoredKey(root, INSTANCE, {
			key: 'fct_VALIDKEY0001',
			id: 'old_row',
			display_prefix: 'fct_VALIDKE',
			role: 'iam.Roles.admin'
		});

		await mintDevKey({ root, instanceUrl: INSTANCE, runner, fetchImpl: meFetcher(200) });

		expect(mintCalls).toHaveLength(0);
		expect(logs.join('\n')).toContain('Kept the stored API key fct_VALIDKE.');
	});

	it('re-mints when the stored key stopped working', async () => {
		makeStack();
		const { runner, mintCalls } = mintRunner();
		writeStoredKey(root, INSTANCE, {
			key: 'fct_EXPIREDKEY1',
			id: 'old_row',
			display_prefix: 'fct_EXPIRED',
			role: 'iam.Roles.admin'
		});

		await mintDevKey({ root, instanceUrl: INSTANCE, runner, fetchImpl: meFetcher(401) });

		expect(mintCalls).toHaveLength(1);
		const stored = JSON.parse(readFileSync(path.join(root, '.facet.local.json'), 'utf8'));
		expect(stored.apiKeys[INSTANCE].key).toBe('fct_ABCDEFGHIJKLMNO');
	});

	it('--force mints even when the stored key works', async () => {
		makeStack();
		const { runner, mintCalls } = mintRunner();
		writeStoredKey(root, INSTANCE, {
			key: 'fct_VALIDKEY0001',
			id: 'old_row',
			display_prefix: 'fct_VALIDKE',
			role: 'iam.Roles.admin'
		});

		await mintDevKey({
			root,
			instanceUrl: INSTANCE,
			runner,
			force: true,
			fetchImpl: meFetcher(200)
		});

		expect(mintCalls).toHaveLength(1);
	});

	it('--role mints for that role even when a key is stored', async () => {
		makeStack();
		const { runner, mintCalls } = mintRunner();
		writeStoredKey(root, INSTANCE, {
			key: 'fct_VALIDKEY0001',
			id: 'old_row',
			display_prefix: 'fct_VALIDKE',
			role: 'iam.Roles.admin'
		});

		await mintDevKey({
			root,
			instanceUrl: INSTANCE,
			runner,
			role: 'editor',
			fetchImpl: meFetcher(200)
		});

		expect(mintCalls).toHaveLength(1);
		expect(mintCalls[0]).toContain('editor');
	});

	it('refuses a folder that holds no dev stack', async () => {
		const { runner, mintCalls } = mintRunner();

		await expect(mintDevKey({ root, instanceUrl: INSTANCE, runner })).rejects.toThrow(
			/No dev stack in .*\.facet-stack\.json is missing/
		);
		expect(mintCalls).toHaveLength(0);
	});

	it('refuses a stack that is not running', async () => {
		makeStack();
		const runner: CaptureRunner = (_cmd, args) => {
			if (args.includes('ps')) {
				return { code: 0, stdout: '', stderr: '' };
			}
			return { code: 0, stdout: '', stderr: '' };
		};

		await expect(mintDevKey({ root, instanceUrl: INSTANCE, runner })).rejects.toThrow(
			/The dev stack is not running/
		);
	});

	it('raises the container error when the mint fails', async () => {
		makeStack();
		const runner: CaptureRunner = (_cmd, args) => {
			if (args.includes('ps')) {
				return { code: 0, stdout: 'c1\n', stderr: '' };
			}
			return {
				code: 1,
				stdout: '',
				stderr: "Error: role 'nope' is not assigned to this account"
			};
		};

		await expect(mintDevKey({ root, instanceUrl: INSTANCE, runner })).rejects.toThrow(
			/keys:create failed with exit code 1.*not assigned to this account/s
		);
	});

	it('reads the JSON answer past docker compose noise', async () => {
		makeStack();
		const { runner } = mintRunner(
			'WARN[0000] some compose notice\n\n' + mintJson() + 'Container facet-backend  Healthy\n'
		);

		await mintDevKey({ root, instanceUrl: INSTANCE, runner });

		const stored = JSON.parse(readFileSync(path.join(root, '.facet.local.json'), 'utf8'));
		expect(stored.apiKeys[INSTANCE].key).toBe('fct_ABCDEFGHIJKLMNO');
	});
});

describe('runDevKey', () => {
	it('resolves the instance URL from the stack config and mints', async () => {
		makeStack();
		writeFileSync(
			path.join(root, 'facet.config.json'),
			JSON.stringify({
				defaultTarget: 'dev',
				targets: { dev: { url: INSTANCE } }
			})
		);
		const { runner, mintCalls } = mintRunner();

		await runDevKey({ dir: root, runner });

		expect(mintCalls).toHaveLength(1);
		expect(existsSync(path.join(root, '.facet.local.json'))).toBe(true);
	});
});
