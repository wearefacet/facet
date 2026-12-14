#!/usr/bin/env node
// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { Command } from 'commander';
import { createRequire } from 'node:module';
import { realpathSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { errorMessage } from './util.js';
import { PromptError } from './commands/context.js';
import { DevicePendingError } from './login.js';
import { runInit, type InitOptions } from './commands/init.js';
import { runSetupDev, type SetupDevOptions } from './commands/setup-dev.js';
import { runDevKey } from './commands/dev-key.js';
import { runDevStatus } from './commands/dev-status.js';
import { runDevStop } from './commands/dev-stop.js';
import { runConnect } from './commands/connect.js';
import { runApikey, runApikeySet } from './commands/apikey.js';
import { runHost } from './commands/host.js';
import { runLogin } from './commands/login.js';
import { runLogout } from './commands/logout.js';
import { runWhoami } from './commands/whoami.js';
import { runDiscover, type DiscoverOptions } from './commands/discover.js';
import { runDeploy } from './commands/deploy.js';
import { runReleases } from './commands/releases.js';
import { runRollback } from './commands/rollback.js';

const require = createRequire(import.meta.url);
const { version } = require('../package.json') as { version: string };

/** Options every command accepts for picking the instance. */
interface TargetOptions {
	target?: string;
}

/** Raw commander options for the device sign-in modes. */
interface DeviceOptions {
	device?: boolean;
	wait?: boolean;
	resume?: boolean;
	timeout?: string;
}

/** Turns commander's raw device options into the runner options. */
function toDeviceOptions(opts: DeviceOptions): {
	device: boolean;
	noWait: boolean;
	resume: boolean;
	timeout: number | undefined;
} {
	return {
		device: opts.device === true,
		// Commander reads `--no-wait` as `wait === false`.
		noWait: opts.wait === false,
		resume: opts.resume === true,
		timeout:
			opts.timeout === undefined ? undefined : Number.parseInt(opts.timeout, 10)
	};
}

/** Raw commander options for `dev:install` and its deprecated alias. */
interface DevInstallOptions {
	dir?: string;
	hostname?: string;
	port?: string;
	watch?: string | boolean;
	start?: boolean;
	key?: boolean;
	force?: boolean;
	reset?: boolean;
	yes?: boolean;
}

/** Turns commander's raw option bag into the `runSetupDev` options. */
function toSetupOptions(opts: DevInstallOptions): SetupDevOptions {
	return {
		dir: opts.dir,
		hostname: opts.hostname,
		port: opts.port === undefined ? undefined : Number.parseInt(opts.port, 10),
		watch: opts.watch === false ? false : (opts.watch as string | undefined),
		noStart: opts.start === false,
		noKey: opts.key === false,
		force: opts.force,
		reset: opts.reset,
		yes: opts.yes
	};
}

/**
 * One error boundary for every command: a failure prints to stderr and sets
 * a failing exit code, so scripts never read the run as a success.
 *
 * A refused or unanswered prompt is a usage error (exit 2): the run needs a
 * flag or a terminal, not a retry.
 */
function action<Args extends unknown[]>(
	run: (...args: Args) => Promise<void>
): (...args: Args) => Promise<void> {
	return async (...args: Args) => {
		try {
			await run(...args);
		} catch (error) {
			console.error(`error: ${errorMessage(error)}`);
			process.exitCode = error instanceof PromptError
				? 2
				: error instanceof DevicePendingError
					? 3
					: 1;
		}
	};
}

export function createProgram(): Command {
	const program = new Command();

	program.name('facet-cli').description('Command-line interface for Facet.').version(version);

	program
		.command('init')
		.description('Write a facet.config.json file for this project.')
		.option('--yes', 'Create the app without asking for confirmation.')
		.option('--app <slug>', 'App slug to write to the config.')
		.option('--build <dir>', 'Build folder to upload (default: dist).')
		.option('--server <url>', 'Facet instance URL to add as the default target.')
		.action(action((opts: InitOptions) => runInit(process.cwd(), opts)));

	program
		.command('dev:install')
		.description('Create or repair a local dev instance (idempotent).')
		.option('--dir <path>', 'Folder to hold the stack (default: current directory).')
		.option('--hostname <name>', 'Public hostname (default: facet.localhost).')
		.option('--port <n>', 'HTTPS port (default: 3443).')
		.option('--watch <dir>', 'Folder for your own doctypes (default: domains).')
		.option('--no-watch', 'Do not watch a folder for doctypes.')
		.option('--no-start', 'Write the stack files but do not start it.')
		.option('--no-key', 'Do not fetch an API key after the stack starts.')
		.option('--force', 'Recreate containers and pull images. Data and secrets are kept.')
		.option(
			'--reset',
			'Delete the database and all volumes, then rebuild. Keeps the doctype folder.'
		)
		.option('--yes', 'Non-interactive: take every default.')
		.action(action((opts: DevInstallOptions) => runSetupDev(toSetupOptions(opts))));

	// Older releases shipped this name. It stays a hidden alias so scripts and
	// documentation written against it keep working.
	program
		.command('setup-dev', { hidden: true })
		.description('Deprecated alias for dev:install.')
		.option('--dir <path>', 'Folder to hold the stack (default: current directory).')
		.option('--hostname <name>', 'Public hostname (default: facet.localhost).')
		.option('--port <n>', 'HTTPS port (default: 3443).')
		.option('--watch <dir>', 'Folder for your own doctypes (default: domains).')
		.option('--no-watch', 'Do not watch a folder for doctypes.')
		.option('--no-start', 'Write the stack files but do not start it.')
		.option('--no-key', 'Do not fetch an API key after the stack starts.')
		.option('--force', 'Recreate containers and pull images. Data and secrets are kept.')
		.option(
			'--reset',
			'Delete the database and all volumes, then rebuild. Keeps the doctype folder.'
		)
		.option('--yes', 'Non-interactive: take every default.')
		.action(
			action((opts: DevInstallOptions) => {
				console.error('warning: "setup-dev" is deprecated; use "dev:install".');
				return runSetupDev(toSetupOptions(opts));
			})
		);

	program
		.command('dev:key')
		.description('Mint the dev API key for a local stack through the backend (no browser).')
		.option('--dir <path>', 'Folder holding the stack (default: current directory).')
		.option('--force', 'Mint a new key even when the stored one still works.')
		.option('--role <name>', 'Role to pin the key to (id or name; the dev admin must hold it).')
		.action(
			action((opts: { dir?: string; force?: boolean; role?: string }) =>
				runDevKey({ dir: opts.dir, force: opts.force, role: opts.role })
			)
		);

	program
		.command('dev:status')
		.description('Show whether the local dev stack is present and healthy.')
		.option('--dir <path>', 'Folder holding the stack (default: current directory).')
		.action(
			action(async (opts: { dir?: string }) => {
				process.exitCode = runDevStatus({ dir: opts.dir });
			})
		);

	program
		.command('dev:stop')
		.description('Stop the local dev stack. Data is kept.')
		.option('--dir <path>', 'Folder holding the stack (default: current directory).')
		.option('--remove', 'Remove the containers too, keeping every volume.')
		.action(
			action(async (opts: { dir?: string; remove?: boolean }) => {
				process.exitCode = runDevStop({ dir: opts.dir, remove: opts.remove });
			})
		);

	program
		.command('connect')
		.description('Sign in to a Facet instance and optionally store a project API key.')
		.option('--target <name>', 'Named target from facet.config.json to connect to.')
		.option('--role <name>', 'Role to pin the key to (id or name; default: your active role).')
		.option('--yes', 'Store the API key without asking.')
		.option('--no-key', 'Sign in only; never ask about a key.')
		.option('--name <name>', 'API key name (default: facet-cli).')
		.option('--url <url>', 'Instance URL when this folder has no facet.config.json.')
		.option('--json', 'Print one JSON result object instead of text lines.')
		.option('--device', 'Sign in with the device code flow (for agents and remote hosts).')
		.option('--no-wait', 'Print the sign-in URL and exit; finish with --resume.')
		.option('--resume', 'Finish a device sign-in started with --no-wait.')
		.option('--timeout <seconds>', 'How long --resume waits for approval (default: time left).')
		.action(
			action(
				(
					opts: TargetOptions & {
						role?: string;
						yes?: boolean;
						key?: boolean;
						name?: string;
						url?: string;
						json?: boolean;
					} & DeviceOptions
				) =>
					runConnect(process.cwd(), opts.target, {
						role: opts.role,
						yes: opts.yes === true,
						noKey: opts.key === false,
						name: opts.name,
						url: opts.url,
						json: opts.json === true,
						...toDeviceOptions(opts)
					})
			)
		);

	program
		.command('apikey')
		.description('Print the stored API key for this project (for Authorization: Bearer).')
		.option('--target <name>', 'Named target from facet.config.json to read the key for.')
		.option(
			'--set <key>',
			'Store a key made in the web UI. Pass - to read the key from stdin.'
		)
		.action(
			action((opts: TargetOptions & { set?: string }) => {
				if (opts.set === undefined) {
					return runApikey(process.cwd(), opts.target);
				}
				return runApikeySet(process.cwd(), opts.target, opts.set);
			})
		);

	program
		.command('host')
		.description('Print the instance URL for this project (for building request URLs).')
		.option('--target <name>', 'Named target from facet.config.json to read the URL for.')
		.action(action((opts: TargetOptions) => runHost(process.cwd(), opts.target)));

	program
		.command('login')
		.description('Sign in to a Facet instance and store the session.')
		.option('--target <name>', 'Named target from facet.config.json to sign in to.')
		.option('--device', 'Sign in with the device code flow (for agents and remote hosts).')
		.option('--no-wait', 'Print the sign-in URL and exit; finish with --resume.')
		.option('--resume', 'Finish a device sign-in started with --no-wait.')
		.option('--timeout <seconds>', 'How long --resume waits for approval (default: time left).')
		.action(
			action((opts: TargetOptions & DeviceOptions) =>
				runLogin(process.cwd(), opts.target, toDeviceOptions(opts))
			)
		);

	program
		.command('logout')
		.description('Remove the stored session for a Facet instance.')
		.option('--target <name>', 'Named target from facet.config.json to sign out of.')
		.action(action((opts: TargetOptions) => runLogout(process.cwd(), opts.target)));

	program
		.command('whoami')
		.description('Show the stored account, role, instance, and active revision.')
		.option('--target <name>', 'Named target from facet.config.json to ask.')
		.action(action((opts: TargetOptions) => runWhoami(process.cwd(), opts.target)));

	program
		.command('discover')
		.description('Fetch the app discovery payload: permissions, grants, doctype schemas.')
		.option('--target <name>', 'Named target from facet.config.json to ask.')
		.option('--app <slug>', 'App slug to ask for (default: "app" from facet.config.json).')
		.option('--role <id>', 'Role to build the answer for (default: your active role).')
		.option(
			'--out <file>',
			'Write the payload to a file; later runs revalidate it with the stored ETag.'
		)
		.action(action((opts: DiscoverOptions) => runDiscover(process.cwd(), opts)));

	program
		.command('deploy')
		.description('Upload the build folder as a new deployment of the app.')
		.option('--target <name>', 'Named target from facet.config.json to deploy to.')
		.option('--note <text>', 'Short note to attach to the new deployment.')
		.option('--no-activate', 'Keep the new deployment inactive after the upload.')
		.action(
			action((opts: TargetOptions & { note?: string; activate?: boolean }) =>
				runDeploy(process.cwd(), opts)
			)
		);

	program
		.command('releases')
		.description('List the deployments of the app, newest first.')
		.option('--target <name>', 'Named target from facet.config.json to ask.')
		.action(action((opts: TargetOptions) => runReleases(process.cwd(), opts.target)));

	program
		.command('rollback <revision>')
		.description('Set an older revision as the active deployment.')
		.option('--target <name>', 'Named target from facet.config.json to ask.')
		.action(
			action((revision: string, opts: TargetOptions) =>
				runRollback(process.cwd(), revision, opts.target)
			)
		);

	return program;
}

// Run only when executed directly, so test files can import createProgram
// without the module parsing the test runner arguments.
//
// Resolve symlinks on both sides before comparing. Under a bin symlink (npx,
// a global install) argv[1] is the symlink path while import.meta.url is the
// real path, because Node resolves symlinks for modules. Under
// --preserve-symlinks-main the asymmetry flips: import.meta.url keeps the
// symlink path while a resolved argv[1] does not. Without realpath on both
// sides one of the layouts never matches and the CLI prints nothing.
function isDirectRun(): boolean {
	const argv1 = process.argv[1];
	if (!argv1) return false;
	try {
		const entry = pathToFileURL(realpathSync(argv1)).href;
		const self = pathToFileURL(realpathSync(fileURLToPath(import.meta.url))).href;
		return entry === self;
	} catch {
		return false;
	}
}

if (isDirectRun()) {
	createProgram().parse(process.argv);
}
