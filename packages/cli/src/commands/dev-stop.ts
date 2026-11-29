// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { parseStackMarker } from '../devcompose.js';

const MARKER_FILE = '.facet-stack.json';

/** Runs a command and returns its exit code; injectable so tests never spawn. */
export type StopRunner = (command: string, args: string[], cwd: string) => number;

const defaultRunner: StopRunner = (command, args, cwd) => {
	const result = spawnSync(command, args, { cwd, stdio: 'inherit' });
	if (result.error !== undefined) {
		return 1;
	}
	return result.status ?? 1;
};

export interface DevStopOptions {
	/** Folder holding the stack; defaults to the current working directory. */
	dir?: string;
	/** Remove the containers as well, keeping every volume. */
	remove?: boolean;
	/** Test seam. */
	runner?: StopRunner;
}

/**
 * Stops the dev stack in a folder. Volumes are never removed here, so the
 * database, secrets, and the watched folder survive; `dev:install` starts the
 * same stack again. Destructive removal is `dev:install --reset`.
 */
export function runDevStop(options: DevStopOptions = {}): number {
	const root = path.resolve(options.dir ?? process.cwd());
	const runner = options.runner ?? defaultRunner;

	if (!existsSync(path.join(root, 'compose.yml'))) {
		console.error(`No dev stack in ${root}.`);
		return 1;
	}

	const markerFile = path.join(root, MARKER_FILE);
	const marker = existsSync(markerFile)
		? parseStackMarker(readFileSync(markerFile, 'utf8'))
		: undefined;
	const projectName =
		marker?.projectName ?? readEnvValue(root, 'COMPOSE_PROJECT_NAME') ?? 'facet-dev';

	const args = options.remove === true ? ['compose', 'down'] : ['compose', 'stop'];
	console.log(`${options.remove === true ? 'Removing' : 'Stopping'} "${projectName}"…`);
	const code = runner('docker', args, root);
	if (code !== 0) {
		console.error('docker compose failed. Check the output above.');
		return code;
	}

	console.log('');
	console.log('Stopped. Data is kept.');
	console.log('  Start again:  facet-cli dev:install');
	console.log('  Wipe data:    facet-cli dev:install --reset');
	return 0;
}

/** Reads one value from the stack `.env`, or undefined. */
function readEnvValue(root: string, key: string): string | undefined {
	const file = path.join(root, '.env');
	if (!existsSync(file)) {
		return undefined;
	}
	for (const raw of readFileSync(file, 'utf8').split('\n')) {
		const line = raw.trim();
		if (line.startsWith(`${key}=`)) {
			return line.slice(key.length + 1).trim();
		}
	}
	return undefined;
}
