// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { requestJson } from '../api.js';
import { apiKeysSettingsUrl } from '../util.js';
import { loadContext } from './context.js';
import {
	LocalConfigError,
	LOCAL_CONFIG_FILE,
	readStoredKey,
	writeStoredKey,
	type StoredKey
} from '../keyfile.js';

/** Raised when no key is stored for the configured instance. */
export class NoStoredKeyError extends Error {
	constructor(instanceUrl: string) {
		super(
			`No API key stored for ${instanceUrl} in ${LOCAL_CONFIG_FILE}. ` +
				`Create a key at ${apiKeysSettingsUrl(instanceUrl)} and store it with "facet-cli apikey --set -".`
		);
		this.name = 'NoStoredKeyError';
	}
}

export interface ApikeySetOptions {
	/** Test seam. */
	fetchImpl?: typeof fetch;
}

/** The account profile `/Api/iam/me` answers with. */
interface MeResponse {
	account: { id: string };
	active_role: string;
}

/** One row of `GET /Api/iam/keys` — the secret never appears there. */
interface KeyRow {
	id: string;
	name: string;
	display_prefix: string;
	role_id: string;
	expires_at: string | null;
	revoked_at: string | null;
}

/**
 * Prints the stored API key for the configured target to stdout, so a shell
 * can inline it: `Authorization: Bearer $(facet-cli apikey)`. Prints nothing
 * but the raw token — no banner — so a command substitution stays clean.
 * Fails when no key is stored; the error goes to stderr.
 */
export async function runApikey(root: string, targetName?: string): Promise<void> {
	const { instanceUrl } = loadContext(root, targetName);
	const stored = readStoredKey(root, instanceUrl);
	if (stored === undefined) {
		throw new NoStoredKeyError(instanceUrl);
	}
	if (stored.expires_at !== undefined) {
		const expires = Date.parse(stored.expires_at);
		if (!Number.isNaN(expires) && expires <= Date.now()) {
			throw new LocalConfigError(
				`The stored API key for ${instanceUrl} expired at ${stored.expires_at}. ` +
					`Create a new key at ${apiKeysSettingsUrl(instanceUrl)} and store it with "facet-cli apikey --set -".`
			);
		}
	}
	process.stdout.write(`${stored.key}\n`);
}

/**
 * Stores a key a human made in the web UI (Settings → API keys) and handed
 * over out of band — the fallback for instances where the CLI cannot run an
 * OAuth flow at all. The key is validated against `/Api/iam/me` before it is
 * stored, so a typo never lands in `.facet.local.json`. The raw token is
 * read once and never printed back.
 */
export async function runApikeySet(
	root: string,
	targetName: string | undefined,
	keyValue: string | undefined,
	options: ApikeySetOptions = {}
): Promise<void> {
	const { instanceUrl } = loadContext(root, targetName);

	const key = await readKeyValue(keyValue);
	if (key === null) {
		throw new LocalConfigError(
			'Give the key with --set <key>, or pipe it: facet-cli apikey --set -  (then paste, Ctrl-D to end).'
		);
	}

	// The validation read also yields the account and the active role.
	const fetchImpl = options.fetchImpl ?? fetch;
	const me = await requestJson<MeResponse>(instanceUrl, '/Api/iam/me', {
		token: key,
		fetchImpl
	}).catch(() => {
		throw new LocalConfigError(
			`The key was not accepted by ${instanceUrl}. Nothing was stored. ` +
				`Check the key — it must be a live user-owned fct_ token.`
		);
	});
	const role = me.active_role;
	if (typeof role !== 'string' || role === '') {
		throw new LocalConfigError(`The instance answered without a role. Nothing was stored.`);
	}

	// The identifying fields ride the key list; a brand-new key that has not
	// been listed yet (or a list that hides it) stores a null row id and a
	// locally computed prefix.
	const displayPrefix = key.slice(0, 10);
	let id: string | null = null;
	let expiresAt: string | undefined;
	try {
		const rows = await requestJson<KeyRow[]>(instanceUrl, '/Api/iam/keys', {
			token: key,
			fetchImpl
		});
		const match = (Array.isArray(rows) ? rows : []).find(
			(row) => row.display_prefix === displayPrefix && row.revoked_at === null
		);
		if (match !== undefined) {
			id = match.id;
			expiresAt = match.expires_at ?? undefined;
		}
	} catch {
		// The list is an enrichment — a failure keeps the local fields.
	}

	const stored: StoredKey = {
		key,
		id,
		display_prefix: displayPrefix,
		role,
		...(expiresAt !== undefined ? { expires_at: expiresAt } : {})
	};
	writeStoredKey(root, instanceUrl, stored);
	console.log(`Stored API key ${stored.display_prefix} (role ${role}).`);
}

/**
 * Resolves the `--set` value. `-` reads one line from stdin, so the key can
 * stay out of shell history. A missing value means the caller gave no key.
 */
async function readKeyValue(keyValue: string | undefined): Promise<string | null> {
	if (keyValue === undefined) {
		return null;
	}
	if (keyValue !== '-') {
		return keyValue.trim();
	}
	const chunks: string[] = [];
	for await (const chunk of process.stdin) {
		chunks.push(typeof chunk === 'string' ? chunk : chunk.toString('utf8'));
	}
	const piped = chunks.join('').trim();
	return piped === '' ? null : piped;
}
