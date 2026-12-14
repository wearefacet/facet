// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { afterAll, describe, expect, it } from 'vitest';

const PACKAGE_VERSION = JSON.parse(
	readFileSync(new URL('../package.json', import.meta.url), 'utf8')
).version as string;

const DIST_INDEX = fileURLToPath(new URL('../dist/index.js', import.meta.url));

// Scratch link for the spawned runs. It sits directly next to dist/index.js
// because under --preserve-symlinks-main the entry's relative imports resolve
// against the symlink's own folder.
const ENTRY_LINK = fileURLToPath(new URL('../dist/.entry-guard-cli', import.meta.url));

afterAll(() => {
	rmSync(ENTRY_LINK, { force: true });
});

/** Creates a symlink to the entry; throws where file symlinks are not allowed. */
function makeEntrySymlink(): string {
	rmSync(ENTRY_LINK, { force: true });
	symlinkSync(DIST_INDEX, ENTRY_LINK);
	return ENTRY_LINK;
}

describe.skipIf(!existsSync(DIST_INDEX))(
	'cli entry guard (a built dist is needed — `npm test` builds first)',
	() => {
		it('runs through a symlinked entry, the way a global-bin install lays out', (ctx) => {
			let link: string;
			try {
				link = makeEntrySymlink();
			} catch {
				ctx.skip(); // Windows without symlink privileges
				return;
			}
			const run = spawnSync(process.execPath, [link, '--version'], { encoding: 'utf8' });
			expect(run.status).toBe(0);
			expect(run.stdout).toContain(PACKAGE_VERSION);
		});

		it('runs through a symlinked entry even under --preserve-symlinks-main', (ctx) => {
			let link: string;
			try {
				link = makeEntrySymlink();
			} catch {
				ctx.skip(); // Windows without symlink privileges
				return;
			}
			const run = spawnSync(process.execPath, ['--preserve-symlinks-main', link, '--version'], {
				encoding: 'utf8'
			});
			expect(run.status).toBe(0);
			expect(run.stdout).toContain(PACKAGE_VERSION);
		});

		it('runs through the real entry path', () => {
			const run = spawnSync(process.execPath, [DIST_INDEX, '--version'], { encoding: 'utf8' });
			expect(run.status).toBe(0);
			expect(run.stdout).toContain(PACKAGE_VERSION);
		});

		it('does not parse argv when the module is imported instead of executed', () => {
			const runner = [
				"process.argv = ['node', 'test-runner', '--version'];",
				`await import(${JSON.stringify(pathToFileURL(DIST_INDEX).href)});`,
				"console.log('imported-without-parsing');"
			].join('\n');
			const run = spawnSync(process.execPath, ['--input-type=module', '--eval', runner], {
				encoding: 'utf8',
				cwd: tmpdir()
			});
			expect(run.status).toBe(0);
			expect(run.stdout).toContain('imported-without-parsing');
			expect(run.stdout).not.toContain(PACKAGE_VERSION);
		});
	}
);
