// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { readFileSync, writeFileSync } from 'node:fs';
import { loadContext } from './context.js';

/** Options of `facet-cli discover` (commander's raw bag). */
export interface DiscoverOptions {
	target?: string;
	app?: string;
	role?: string;
	out?: string;
}

/**
 * Reads the ETag an earlier run stored at the top level of the `--out` file.
 * No file, unparsable JSON, or no `etag` key means: fetch the whole answer.
 */
function storedEtag(file: string): string | undefined {
	try {
		const parsed = JSON.parse(readFileSync(file, 'utf8')) as { etag?: unknown };
		return typeof parsed.etag === 'string' && parsed.etag !== '' ? parsed.etag : undefined;
	} catch {
		return undefined;
	}
}

/** Writes the payload with the ETag at the top level, for the next run's revalidation. */
function writeDiscovery(file: string, etag: string | null, body: unknown): void {
	const doc =
		typeof body === 'object' && body !== null && !Array.isArray(body)
			? (body as Record<string, unknown>)
			: {};
	writeFileSync(file, `${JSON.stringify({ etag, ...doc }, null, '\t')}\n`);
}

/**
 * Fetches the app's data cross-section: the effective permissions, the
 * declared grants with their per-role activity, and the reachable doctype
 * schemas. With `--out`, the file carries the ETag and every later run
 * revalidates it — a `304` leaves the file untouched and prints `unchanged`,
 * so a coding agent can run `discover` before every build step at almost no
 * cost.
 */
export async function runDiscover(root: string, opts: DiscoverOptions): Promise<void> {
	const { config, api } = loadContext(root, opts.target);

	const slug = opts.app ?? config.app;
	if (slug === undefined || slug === '') {
		throw new Error('No app given. Pass --app <slug> or set "app" in facet.config.json.');
	}

	const file = opts.out;
	const etag = file === undefined ? undefined : storedEtag(file);

	const result = await api.discovery(slug, { role: opts.role, etag });
	if (result === null) {
		console.log('unchanged');
		return;
	}

	if (file !== undefined) {
		writeDiscovery(file, result.etag, result.body);
		console.log(`written: ${file}`);
		return;
	}
	console.log(JSON.stringify(result.body, null, '\t'));
}
