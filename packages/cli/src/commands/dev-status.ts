// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { instanceUrl, parseStackMarker, type StackMarker } from '../devcompose.js';

/** The stack files `dev:install` writes. */
const STACK_FILES = [
	'compose.yml',
	'.env',
	'config.dev.yml',
	'Caddyfile.prod',
	'facet.config.json'
];

const MARKER_FILE = '.facet-stack.json';

/** Runs a command and captures its stdout; injectable so tests never spawn. */
export type StatusRunner = (command: string, args: string[], cwd: string) => string | undefined;

const defaultRunner: StatusRunner = (command, args, cwd) => {
	const result = spawnSync(command, args, { cwd, encoding: 'utf8' });
	if (result.error !== undefined || result.status !== 0) {
		return undefined;
	}
	return result.stdout;
};

export interface DevStatusOptions {
	/** Folder holding the stack; defaults to the current working directory. */
	dir?: string;
	/** Test seam. */
	runner?: StatusRunner;
}

/** One service row from `docker compose ps`. */
interface ServiceRow {
	name: string;
	service: string;
	state: string;
	health: string;
}

/**
 * Prints what the dev stack in a folder is: its project name, URL, seed state,
 * services, and volumes. Read-only — it never starts, stops, or writes
 * anything. Returns the process exit code: `0` when the stack is present and
 * every service runs, `1` otherwise, so scripts can gate on it.
 */
export function runDevStatus(options: DevStatusOptions = {}): number {
	const root = path.resolve(options.dir ?? process.cwd());
	const runner = options.runner ?? defaultRunner;

	const present = STACK_FILES.filter((file) => existsSync(path.join(root, file)));
	if (present.length === 0) {
		console.log(`No dev stack in ${root}.`);
		console.log('Create one with: facet-cli dev:install');
		return 1;
	}

	const env = parseEnvFile(readFileSync(path.join(root, '.env'), 'utf8'));
	const markerFile = path.join(root, MARKER_FILE);
	const marker: StackMarker | undefined = existsSync(markerFile)
		? parseStackMarker(readFileSync(markerFile, 'utf8'))
		: undefined;

	const hostname = env.get('FACET_HOSTNAME') ?? 'facet.localhost';
	const port = Number.parseInt(env.get('HTTPS_PORT') ?? '3443', 10);
	const projectName = marker?.projectName ?? env.get('COMPOSE_PROJECT_NAME') ?? 'facet-dev';

	console.log(`Stack:    ${root}`);
	console.log(`Project:  ${projectName}`);
	console.log(`URL:      ${instanceUrl({ hostname, port })}`);
	console.log(
		`Seeded:   ${marker?.seededAt === undefined ? 'no (first install has not completed)' : marker.seededAt}`
	);
	console.log(`Doctypes: ${marker?.watchFolder === undefined ? 'off' : `./${marker.watchFolder}`}`);

	const services = readServices(root, projectName, runner);
	if (services === undefined) {
		console.log('Services: docker compose is not answering');
		return 1;
	}
	if (services.length === 0) {
		console.log('Services: none running');
		return 1;
	}

	const unhealthy = services.filter((service) => !isHealthy(service));
	const rows = services.map((service) => `${service.service} ${describe(service)}`).join(' · ');
	console.log(`Services: ${rows}`);

	const volumes = readVolumes(projectName, runner);
	console.log(`Volumes:  ${volumes.length === 0 ? 'none' : volumes.join(' · ')}`);

	if (unhealthy.length > 0) {
		console.log('');
		console.log(`Not healthy: ${unhealthy.map((service) => service.service).join(', ')}.`);
		console.log('Repair with: facet-cli dev:install --force');
		return 1;
	}
	return 0;
}

/** Reads the compose services, or undefined when compose does not answer. */
function readServices(
	root: string,
	projectName: string,
	runner: StatusRunner
): ServiceRow[] | undefined {
	const raw = runner('docker', ['compose', 'ps', '--format', 'json'], root);
	if (raw === undefined) {
		return undefined;
	}
	const rows: ServiceRow[] = [];
	for (const line of raw.split('\n')) {
		const trimmed = line.trim();
		if (trimmed === '') {
			continue;
		}
		let parsed: unknown;
		try {
			parsed = JSON.parse(trimmed);
		} catch {
			continue;
		}
		if (typeof parsed !== 'object' || parsed === null) {
			continue;
		}
		const record = parsed as Record<string, unknown>;
		rows.push({
			name: typeof record['Name'] === 'string' ? record['Name'] : projectName,
			service: typeof record['Service'] === 'string' ? record['Service'] : 'unknown',
			state: typeof record['State'] === 'string' ? record['State'] : '',
			health: typeof record['Health'] === 'string' ? record['Health'] : ''
		});
	}
	return rows.sort((a, b) => a.service.localeCompare(b.service));
}

/** True when a service runs and has no failing healthcheck. */
function isHealthy(service: ServiceRow): boolean {
	if (service.state !== 'running') {
		return false;
	}
	return service.health === '' || service.health === 'healthy';
}

/** The volume names the project owns, without the project prefix. */
function readVolumes(projectName: string, runner: StatusRunner): string[] {
	const raw = runner('docker', ['volume', 'ls', '--format', '{{.Name}}'], process.cwd());
	if (raw === undefined) {
		return [];
	}
	const prefix = `${projectName}_`;
	return raw
		.split('\n')
		.map((line) => line.trim())
		.filter((name) => name.startsWith(prefix))
		.map((name) => name.slice(prefix.length))
		.sort();
}

/** Human label for one service row. */
function describe(service: ServiceRow): string {
	if (service.state === 'running') {
		return service.health === '' ? 'running' : service.health;
	}
	return service.state === '' ? 'unknown' : service.state;
}

/** Parses the `KEY=VALUE` lines `dev:install` writes into `.env`. */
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
		let value = line.slice(eq + 1).trim();
		if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
			value = value.slice(1, -1);
		}
		values.set(line.slice(0, eq).trim(), value);
	}
	return values;
}
