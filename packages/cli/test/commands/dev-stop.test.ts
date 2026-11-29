// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { runDevStop, type StopRunner } from '../../src/commands/dev-stop.js';

let root: string;
const logs: string[] = [];
const errors: string[] = [];

/** Records commands and returns a fixed exit code. */
function fakeRunner(code = 0): {
	runner: StopRunner;
	calls: Array<{ cmd: string; args: string[] }>;
} {
	const calls: Array<{ cmd: string; args: string[] }> = [];
	const runner: StopRunner = (cmd, args) => {
		calls.push({ cmd, args });
		return code;
	};
	return { runner, calls };
}

beforeEach(() => {
	root = mkdtempSync(path.join(os.tmpdir(), 'facet-cli-dev-stop-'));
	logs.length = 0;
	errors.length = 0;
	vi.spyOn(console, 'log').mockImplementation((message) => logs.push(String(message)));
	vi.spyOn(console, 'error').mockImplementation((message) => errors.push(String(message)));
});

afterEach(() => {
	rmSync(root, { recursive: true, force: true });
	vi.restoreAllMocks();
});

describe('dev:stop', () => {
	it('fails when the folder holds no stack', () => {
		const { runner, calls } = fakeRunner();
		const code = runDevStop({ dir: root, runner });
		expect(code).toBe(1);
		expect(calls).toHaveLength(0);
		expect(errors.join('\n')).toContain('No dev stack');
	});

	it('stops without touching volumes', () => {
		writeFileSync(path.join(root, 'compose.yml'), '');
		const { runner, calls } = fakeRunner();

		const code = runDevStop({ dir: root, runner });

		expect(code).toBe(0);
		expect(calls).toEqual([{ cmd: 'docker', args: ['compose', 'stop'] }]);
		expect(logs.join('\n')).toContain('Data is kept');
		expect(logs.join('\n')).toContain('dev:install --reset');
	});

	it('removes containers with --remove, still without volumes', () => {
		writeFileSync(path.join(root, 'compose.yml'), '');
		const { runner, calls } = fakeRunner();

		runDevStop({ dir: root, remove: true, runner });

		expect(calls).toEqual([{ cmd: 'docker', args: ['compose', 'down'] }]);
		expect(calls[0]?.args).not.toContain('-v');
	});

	it('names the stack project in its message', () => {
		writeFileSync(path.join(root, 'compose.yml'), '');
		writeFileSync(
			path.join(root, '.facet-stack.json'),
			JSON.stringify({ projectName: 'facet-dev-demo-abc123' })
		);
		const { runner } = fakeRunner();

		runDevStop({ dir: root, runner });

		expect(logs.join('\n')).toContain('facet-dev-demo-abc123');
	});

	it('propagates a docker failure', () => {
		writeFileSync(path.join(root, 'compose.yml'), '');
		const { runner } = fakeRunner(2);

		expect(runDevStop({ dir: root, runner })).toBe(2);
		expect(errors.join('\n')).toContain('docker compose failed');
	});
});
