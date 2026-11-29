// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { runDevStatus, type StatusRunner } from '../../src/commands/dev-status.js';

let root: string;
const logs: string[] = [];

const STACK_FILES = [
	'compose.yml',
	'.env',
	'config.dev.yml',
	'Caddyfile.prod',
	'facet.config.json'
];

/** Writes a minimal stack folder, as `dev:install` would leave it. */
function writeStack(options: { seeded?: boolean; watchFolder?: string } = {}): void {
	mkdirSync(root, { recursive: true });
	for (const file of STACK_FILES) {
		writeFileSync(path.join(root, file), '');
	}
	writeFileSync(
		path.join(root, '.env'),
		'FACET_HOSTNAME=facet.localhost\nHTTPS_PORT=3443\nCOMPOSE_PROJECT_NAME=facet-dev-demo-abc123\n'
	);
	const marker: Record<string, string> = { projectName: 'facet-dev-demo-abc123' };
	if (options.seeded !== false) {
		marker['seededAt'] = '2026-11-29T03:17:00.000Z';
	}
	if (options.watchFolder !== undefined) {
		marker['watchFolder'] = options.watchFolder;
	}
	writeFileSync(path.join(root, '.facet-stack.json'), JSON.stringify(marker));
}

/** A runner that answers compose ps and volume ls. */
function fakeRunner(
	services: Array<{ Service: string; State: string; Health?: string }>,
	volumes: string[] = []
): StatusRunner {
	return (command, args) => {
		if (command !== 'docker') return undefined;
		if (args[0] === 'compose' && args[1] === 'ps') {
			return services.map((row) => JSON.stringify(row)).join('\n');
		}
		if (args[0] === 'volume' && args[1] === 'ls') {
			return volumes.join('\n');
		}
		return undefined;
	};
}

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-dev-status-'));
	logs.length = 0;
	vi.spyOn(console, 'log').mockImplementation((message) => logs.push(String(message)));
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	vi.restoreAllMocks();
});

describe('dev:status', () => {
	it('exits 1 and points at dev:install when no stack exists', () => {
		const code = runDevStatus({ dir: root, runner: fakeRunner([]) });
		expect(code).toBe(1);
		expect(logs.join('\n')).toContain('No dev stack');
		expect(logs.join('\n')).toContain('dev:install');
	});

	it('reports a healthy stack and exits 0', () => {
		writeStack({ watchFolder: 'domains' });
		const code = runDevStatus({
			dir: root,
			runner: fakeRunner(
				[
					{ Service: 'postgres', State: 'running', Health: 'healthy' },
					{ Service: 'backend', State: 'running', Health: 'healthy' }
				],
				['facet-dev-demo-abc123_pg-data', 'facet-dev-demo-abc123_redis-data']
			)
		});

		expect(code).toBe(0);
		const out = logs.join('\n');
		expect(out).toContain('facet-dev-demo-abc123');
		expect(out).toContain('https://facet.localhost:3443');
		expect(out).toContain('2026-11-29T03:17:00.000Z');
		expect(out).toContain('./domains');
		expect(out).toContain('pg-data');
		expect(out).toContain('redis-data');
	});

	it('exits 1 and suggests --force when a service is not healthy', () => {
		writeStack();
		const code = runDevStatus({
			dir: root,
			runner: fakeRunner([{ Service: 'backend', State: 'restarting' }])
		});

		expect(code).toBe(1);
		expect(logs.join('\n')).toContain('dev:install --force');
	});

	it('treats a missing healthcheck as healthy while running', () => {
		writeStack();
		const code = runDevStatus({
			dir: root,
			runner: fakeRunner([{ Service: 'caddy', State: 'running' }])
		});
		expect(code).toBe(0);
	});

	it('reports a stack whose first install never finished', () => {
		writeStack({ seeded: false });
		const code = runDevStatus({
			dir: root,
			runner: fakeRunner([{ Service: 'backend', State: 'running', Health: 'healthy' }])
		});

		expect(code).toBe(0);
		expect(logs.join('\n')).toContain('no (first install has not completed)');
	});

	it('exits 1 when compose does not answer', () => {
		writeStack();
		const code = runDevStatus({ dir: root, runner: () => undefined });
		expect(code).toBe(1);
		expect(logs.join('\n')).toContain('docker compose is not answering');
	});

	it('writes nothing', () => {
		writeStack();
		const before = new Set(logs);
		runDevStatus({ dir: root, runner: fakeRunner([{ Service: 'backend', State: 'running' }]) });
		expect(before.size).toBe(0);
	});
});
