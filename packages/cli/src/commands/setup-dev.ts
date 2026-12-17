// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import {
	composeProjectName,
	GITIGNORE_HEADER,
	instanceUrl,
	parseStackMarker,
	renderCaddyfile,
	renderCompose,
	renderDevConfig,
	renderEnv,
	renderFacetConfig,
	renderGitignore,
	renderStackMarker,
	type DevStackInput,
	type StackMarker
} from '../devcompose.js';
import { generateJwtSigningKey, generateSecret } from '../util.js';
import { confirm, prompt, type PromptFn } from './context.js';
import { defaultCaptureRunner, mintDevKey, REMOTE_HINT, type CaptureRunner } from './dev-key.js';

/** Raised for every failure the user can act on. */
export class SetupError extends Error {
	constructor(message: string) {
		super(message);
		this.name = 'SetupError';
	}
}

/** Runs one command and returns its exit code; injectable so tests never spawn. */
export type Runner = (command: string, args: string[], cwd: string) => number;

const defaultRunner: Runner = (command, args, cwd) => {
	const result = spawnSync(command, args, { cwd, stdio: 'inherit' });
	if (result.error !== undefined) {
		throw new SetupError(`Could not run "${command}": ${result.error.message}`);
	}
	return result.status ?? 1;
};

export interface SetupDevOptions {
	promptFn?: PromptFn;
	/** Directory to scaffold; defaults to the current working directory. */
	dir?: string;
	/** Edge hostname; prompted when absent and interactive. */
	hostname?: string;
	/** Edge HTTPS port; prompted when absent and interactive. */
	port?: number;
	/** Watch folder; `false` disables the watcher. */
	watch?: string | false;
	/** Scaffold only — do not start or bootstrap. */
	noStart?: boolean;
	/** Do not run the API-key (connect) step. */
	noKey?: boolean;
	/** Recreate containers and pull images. Data and secrets are kept. */
	force?: boolean;
	/** Wipe containers, volumes, and the database, then rebuild. Data is lost. */
	reset?: boolean;
	/** Non-interactive: take every default, never prompt. */
	yes?: boolean;
	/** Test seams. */
	runner?: Runner;
	/** Capturing runner for Docker queries (edge port check, key mint); injectable so tests never spawn. */
	captureRunner?: CaptureRunner;
	/** Probes whether a TCP port is free; injectable so tests never bind. */
	portFree?: (port: number) => Promise<boolean>;
	/** Replaces the connect step; receives the instance URL. */
	connect?: (instanceUrl: string) => Promise<void>;
}

interface Answers {
	hostname: string;
	port: number;
	/** Host folder to watch, relative to the stack; `undefined` turns it off. */
	watchFolder?: string;
}

/** The default watcher folder — where folder-authored domain bundles live. */
const DEFAULT_WATCH_FOLDER = 'domains';

/** Files `dev:install` owns. Their presence marks an existing stack. */
const STACK_FILES = [
	'compose.yml',
	'.env',
	'config.dev.yml',
	'Caddyfile.prod',
	'facet.config.json'
];

/** Marker file recording what the stack has done. */
const MARKER_FILE = '.facet-stack.json';

/** The project name older releases hard-coded in `compose.yml`. */
const LEGACY_PROJECT_NAME = 'facet-dev';

/**
 * Takes a folder to a running dev instance, and repairs an existing one:
 * writes the GHCR stack (compose, dev config, `.env`, Caddyfile, facet
 * config), initializes git, converges the containers, seeds the known dev
 * admin once, and mints the dev API key through the backend container.
 *
 * Re-running is safe. Secrets are read from the existing `.env` (Postgres
 * bakes the password into its volume at first init), and the seed is guarded
 * by a marker, because `db_reset` drops the database. Only `--reset` destroys
 * data, and it never touches the watched folder.
 */
export async function runSetupDev(options: SetupDevOptions = {}): Promise<void> {
	const root = path.resolve(options.dir ?? process.cwd());
	const ask = options.promptFn ?? prompt;
	const runner = options.runner ?? defaultRunner;
	const capture = options.captureRunner ?? defaultCaptureRunner;
	const probe = options.portFree ?? portFree;

	if (options.reset === true && options.force === true) {
		throw new SetupError(
			'--reset and --force cannot be combined. --reset already recreates everything.'
		);
	}

	// ── Pre-flight ───────────────────────────────────────────────────────
	requireDocker(runner, root);

	const existing = readExistingStack(root);
	// Captured before any write: the marker is rewritten below, and the seed
	// decision must reflect what the stack had when this run started. A reset
	// wiped the database, so it always reseeds.
	const alreadySeeded = options.reset !== true && existing.marker?.seededAt !== undefined;
	const answers = await resolveAnswers(options, ask, existing.marker);

	// A port already held by this very stack is not a conflict: the container
	// that owns it is recreated below. A stopped stack owns nothing, so another
	// process on the port must still surface before any pull or start.
	const portOwnedByStack =
		existing.marker !== undefined && stackOwnsPort(root, answers.port, capture);
	if (!portOwnedByStack && !(await probe(answers.port))) {
		throw new SetupError(
			`Port ${answers.port} is already in use. Pick another with --port <1-65535>.`
		);
	}

	const projectName = existing.marker?.projectName ?? chooseProjectName(root);

	// `--reset` wipes containers and volumes, but never the watched folder:
	// it holds the user's domain bundles, not stack state.
	if (options.reset === true) {
		await confirmReset(root, projectName, runner, options, ask);
	}

	const input: DevStackInput = {
		hostname: answers.hostname,
		port: answers.port,
		version: process.env['FACET_VERSION'] ?? 'latest',
		postgresPassword: existing.password ?? generateSecret(),
		jwtSigningKey: existing.jwtSigningKey ?? generateJwtSigningKey(),
		projectName,
		...(answers.watchFolder !== undefined ? { watchFolder: answers.watchFolder } : {})
	};

	// ── Write the stack ──────────────────────────────────────────────────
	mkdirSync(root, { recursive: true });
	writeFileSync(path.join(root, 'compose.yml'), renderCompose(input));
	writeFileSync(path.join(root, '.env'), renderEnv(input), { mode: 0o600 });
	writeFileSync(path.join(root, 'config.dev.yml'), renderDevConfig(input));
	writeFileSync(path.join(root, 'Caddyfile.prod'), renderCaddyfile());
	writeFileSync(path.join(root, 'facet.config.json'), renderFacetConfig(input));
	if (answers.watchFolder !== undefined) {
		mkdirSync(path.join(root, answers.watchFolder), { recursive: true });
		writeFileSync(path.join(root, answers.watchFolder, '.gitkeep'), '');
	}
	writeMarker(root, {
		projectName,
		...(alreadySeeded ? { seededAt: existing.marker?.seededAt } : {}),
		...(answers.watchFolder !== undefined ? { watchFolder: answers.watchFolder } : {})
	});
	console.log(`Wrote the dev stack in ${root}.`);

	prepareGit(root, runner, answers.watchFolder);

	if (options.noStart === true) {
		console.log(
			'Skipped start (--no-start). Run "facet-cli dev:status", then "facet-cli dev:install".'
		);
		return;
	}

	// ── Start + bootstrap ────────────────────────────────────────────────
	const upArgs =
		options.force === true
			? ['compose', 'up', '-d', '--wait', '--force-recreate']
			: ['compose', 'up', '-d', '--wait'];
	if (options.force === true) {
		console.log('Pulling images…');
		mustSucceed(runner('docker', ['compose', 'pull'], root), 'docker compose pull');
	}
	console.log('Starting the stack (docker compose up -d --wait)…');
	mustSucceed(runner('docker', upArgs, root), 'docker compose up');

	// Seeding drops the database (`db_reset`), so it runs exactly once per
	// volume. The marker is written only after a successful seed, which makes
	// a run that died here resume at this step.
	if (alreadySeeded) {
		console.log('Skipping the seed: this stack already seeded.');
	} else {
		console.log('Seeding the dev admin (db_reset --yes seed:dev)…');
		mustSucceed(
			runner(
				'docker',
				['compose', 'run', '--rm', 'backend', 'db_reset', '--yes', 'seed:dev'],
				root
			),
			'db_reset seed:dev'
		);
		writeMarker(root, {
			projectName,
			seededAt: new Date().toISOString(),
			...(answers.watchFolder !== undefined ? { watchFolder: answers.watchFolder } : {})
		});
	}

	// ── Report ───────────────────────────────────────────────────────────
	printSummary(input, answers);

	// ── API key ──────────────────────────────────────────────────────────────
	if (options.noKey === true) {
		console.log('Skipped the API key. Run "facet-cli dev:key" to fetch one later.');
		console.log(REMOTE_HINT);
		return;
	}
	if (
		!options.yes &&
		!(await confirm(
			'Fetch an API key now?',
			ask,
			'Pass --yes to fetch one, or --no-key to skip it.'
		))
	) {
		console.log('Skipped the API key. Run "facet-cli dev:key" to fetch one later.');
		console.log(REMOTE_HINT);
		return;
	}
	const url = instanceUrl(input);
	await (options.connect ?? ((u: string) => mintDevKey({ root, instanceUrl: u, runner: capture })))(
		url
	);
}

function requireDocker(runner: Runner, cwd: string): void {
	let code: number;
	try {
		code = runner('docker', ['compose', 'version'], cwd);
	} catch (error) {
		throw new SetupError(
			`Docker is required: ${error instanceof Error ? error.message : String(error)}`
		);
	}
	if (code !== 0) {
		throw new SetupError('Docker with Compose is required. Install it and retry.');
	}
}

/**
 * Asks the questions a stack needs. An existing stack keeps its previous
 * answers as the defaults, so a repair run is Enter, Enter, Enter.
 */
async function resolveAnswers(
	options: SetupDevOptions,
	ask: PromptFn,
	marker: StackMarker | undefined
): Promise<Answers> {
	const defaultHostname = options.hostname ?? 'facet.localhost';
	const defaultPort = options.port === undefined ? 3443 : options.port;

	if (options.yes) {
		return {
			hostname: defaultHostname,
			port: defaultPort,
			watchFolder:
				options.watch === false
					? undefined
					: (options.watch ?? marker?.watchFolder ?? DEFAULT_WATCH_FOLDER)
		};
	}

	const hostname =
		(await ask('Public hostname for this instance', defaultHostname)) || defaultHostname;
	const portAnswer = (await ask('HTTPS port', String(defaultPort))) || String(defaultPort);
	const port = Number.parseInt(portAnswer, 10);
	if (!Number.isInteger(port) || port <= 0 || port > 65535) {
		throw new SetupError(`Invalid port "${portAnswer}". Pass --port <1-65535>.`);
	}

	let watchFolder: string | undefined;
	if (options.watch === false) {
		watchFolder = undefined;
	} else if (typeof options.watch === 'string') {
		watchFolder = options.watch;
	} else {
		const answer = await ask(
			'Folder for your own doctypes — edit YAML here and Facet reloads them live. Leave empty to skip',
			marker?.watchFolder ?? DEFAULT_WATCH_FOLDER
		);
		watchFolder = answer === '' ? undefined : answer;
	}

	return { hostname, port, watchFolder };
}

/**
 * The project name for a stack: a previous name if the folder carries one,
 * otherwise a per-folder name. A stack created by an older release hard-codes
 * `facet-dev` and owns `facet-dev_*` volumes — it keeps that name, so the
 * upgrade does not orphan its data.
 */
function chooseProjectName(root: string): string {
	const marker = readExistingStack(root).marker;
	if (marker !== undefined) {
		return marker.projectName;
	}
	if (existsSync(path.join(root, 'compose.yml')) && existsSync(path.join(root, '.env'))) {
		return LEGACY_PROJECT_NAME;
	}
	return composeProjectName(root);
}

/** Asks before destroying data, then tears the stack down. */
async function confirmReset(
	root: string,
	projectName: string,
	runner: Runner,
	options: SetupDevOptions,
	ask: PromptFn
): Promise<void> {
	if (options.yes !== true) {
		const watchFolder = readExistingStack(root).marker?.watchFolder;
		const kept = watchFolder === undefined ? '' : ` Your ${watchFolder}/ folder is kept.`;
		const ok = await confirm(
			`--reset deletes the database and every container volume of "${projectName}".${kept} Continue?`,
			ask
		);
		if (!ok) {
			throw new SetupError('Reset cancelled. Nothing was changed.');
		}
	}
	console.log(`Tearing down "${projectName}" (docker compose down -v)…`);
	mustSucceed(runner('docker', ['compose', 'down', '-v'], root), 'docker compose down');
}

/**
 * Asks Docker whether this stack's edge container holds the port. Any failure —
 * Docker absent, command error, unparseable output — reads as "not owned", so
 * the TCP probe decides.
 */
function stackOwnsPort(root: string, port: number, capture: CaptureRunner): boolean {
	let result: ReturnType<CaptureRunner>;
	try {
		result = capture('docker', ['compose', 'ps', '--format', 'json'], root);
	} catch {
		return false;
	}
	if (result.code !== 0) {
		return false;
	}
	return parseComposePs(result.stdout).some((entry) => {
		const state = typeof entry['State'] === 'string' ? entry['State'].toLowerCase() : '';
		return entry['Service'] === 'caddy' && state === 'running' && publishesPort(entry, port);
	});
}

/** Accepts both a JSON array and newline-delimited JSON objects. */
function parseComposePs(stdout: string): Record<string, unknown>[] {
	const trimmed = stdout.trim();
	if (trimmed === '') {
		return [];
	}
	try {
		const parsed: unknown = JSON.parse(trimmed);
		if (Array.isArray(parsed)) {
			return parsed.filter(isRecord);
		}
		if (isRecord(parsed)) {
			return [parsed];
		}
	} catch {
		// Older Docker versions print one JSON object per line.
	}
	return trimmed.split('\n').flatMap((line) => {
		const text = line.trim();
		if (text === '') {
			return [];
		}
		try {
			const parsed: unknown = JSON.parse(text);
			return isRecord(parsed) ? [parsed] : [];
		} catch {
			return [];
		}
	});
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === 'object' && value !== null;
}

function publishesPort(entry: Record<string, unknown>, port: number): boolean {
	const publishers = entry['Publishers'];
	if (Array.isArray(publishers)) {
		for (const publisher of publishers) {
			if (
				isRecord(publisher) &&
				typeof publisher['PublishedPort'] === 'number' &&
				publisher['PublishedPort'] === port
			) {
				return true;
			}
		}
	}
	const ports = entry['Ports'];
	return typeof ports === 'string' && ports.includes(`:${port}->`);
}

/** Probes a TCP port: resolves true when nothing listens on it. */
function portFree(port: number): Promise<boolean> {
	return new Promise((resolve) => {
		const server = net.createServer();
		server.once('error', () => resolve(false));
		server.once('listening', () => server.close(() => resolve(true)));
		server.listen(port, '0.0.0.0');
	});
}

/** What an existing stack folder carries. */
interface ExistingStack {
	marker?: StackMarker;
	password?: string;
	jwtSigningKey?: string;
}

/**
 * Reads the marker and the secrets of an existing stack. A stack with secrets
 * that cannot be read fails loud: silently generating new ones would leave the
 * database unreachable, which is a confusing error far from its cause.
 */
function readExistingStack(root: string): ExistingStack {
	const envFile = path.join(root, '.env');
	const markerFile = path.join(root, MARKER_FILE);
	const marker = existsSync(markerFile)
		? parseStackMarker(readFileSync(markerFile, 'utf8'))
		: undefined;

	if (!existsSync(envFile)) {
		return { ...(marker !== undefined ? { marker } : {}) };
	}
	const env = parseEnvFile(readFileSync(envFile, 'utf8'));
	const password = env.get('POSTGRES_PASSWORD');
	const jwt = env.get('JWT_SIGNING_KEY');
	if (password === undefined || password === '') {
		throw new SetupError(
			`${envFile} has no usable POSTGRES_PASSWORD. Run "facet-cli dev:install --reset" to rebuild the stack, or delete ${root} and retry.`
		);
	}
	return {
		...(marker !== undefined ? { marker } : {}),
		password,
		jwtSigningKey: jwt === undefined || jwt === '' ? undefined : jwt
	};
}

/**
 * Parses the `KEY=VALUE` lines `renderEnv` writes. Values are trimmed and may
 * be double-quoted; a quoted value keeps its `\n` escapes verbatim, matching
 * what `renderEnv` emits for the PEM key.
 */
function parseEnvFile(body: string): Map<string, string> {
	const values = new Map<string, string>();
	for (const raw of body.split('\n')) {
		const line = raw.trim();
		if (line === '' || line.startsWith('#')) {
			continue;
		}
		const eq = line.indexOf('=');
		if (eq === -1) {
			continue;
		}
		const key = line.slice(0, eq).trim();
		let value = line.slice(eq + 1).trim();
		if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
			value = value.slice(1, -1);
		}
		values.set(key, value);
	}
	return values;
}

function writeMarker(root: string, marker: StackMarker): void {
	writeFileSync(path.join(root, MARKER_FILE), renderStackMarker(marker));
}

/**
 * `git init` when the folder is not inside a repo, and write `.gitignore`
 * when it is absent. Inside an existing repo, the `.gitignore` is only
 * written when missing, so a host project's file is never clobbered.
 */
function prepareGit(root: string, runner: Runner, watchFolder?: string): void {
	if (!insideGitRepo(root)) {
		const code = runner('git', ['init'], root);
		if (code !== 0) {
			console.warn('warning: git init failed; the folder is not a repository.');
		}
	}
	const gitignore = path.join(root, '.gitignore');
	if (!existsSync(gitignore)) {
		writeFileSync(gitignore, renderGitignore());
	}
	unignoreWatchFolder(gitignore, watchFolder);
}

/**
 * Older releases wrote the watch folder into the generated `.gitignore`,
 * which hid the authored bundles from git. Drop that line from files the CLI
 * generated (the header marks them); a hand-written `.gitignore` is never
 * touched.
 */
function unignoreWatchFolder(file: string, watchFolder?: string): void {
	if (watchFolder === undefined || !existsSync(file)) {
		return;
	}
	const content = readFileSync(file, 'utf8');
	if (!content.startsWith(GITIGNORE_HEADER)) {
		return;
	}
	const line = `${watchFolder}/`;
	const repaired = content
		.split('\n')
		.filter((entry) => entry.trim() !== line)
		.join('\n');
	if (repaired !== content) {
		writeFileSync(file, repaired);
	}
}

/** Walks up from `root` looking for a `.git` directory. */
function insideGitRepo(root: string): boolean {
	let current = root;
	for (;;) {
		if (existsSync(path.join(current, '.git'))) {
			return true;
		}
		const parent = path.dirname(current);
		if (parent === current) {
			return false;
		}
		current = parent;
	}
}

function mustSucceed(code: number, step: string): void {
	if (code !== 0) {
		throw new SetupError(`${step} failed with exit code ${code}. Check the output above.`);
	}
}

function printSummary(input: DevStackInput, answers: Answers): void {
	const url = instanceUrl(input);
	console.log('');
	console.log('Dev instance is ready.');
	console.log(`  URL:        ${url}`);
	console.log(
		'  Admin:      admin@example.tld / admin  (dev credential — never use in production)'
	);
	console.log(
		`  Doctypes:   ${answers.watchFolder === undefined ? 'off' : `./${answers.watchFolder} (edit YAML here, reloads live)`}`
	);
	console.log(`  Project:    ${input.projectName}`);
	console.log('  Status:     facet-cli dev:status');
	console.log('  Stop:       facet-cli dev:stop');
	console.log('  API calls:  Authorization: Bearer $(facet-cli apikey)');
}
