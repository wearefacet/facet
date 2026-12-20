// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { generateKeyPairSync, randomBytes } from 'node:crypto';

/** The web UI page where an account creates its own API keys. */
export function apiKeysSettingsUrl(instanceUrl: string): string {
	return `${instanceUrl.replace(/\/+$/, '')}/Settings/api-keys`;
}

/** Renders any thrown value as a readable message. */
export function errorMessage(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

/**
 * Strips the `{domain}.{Doctype}.` prefix from a stored reference token so
 * it compares equal to the bare `meta.id` the list routes return. Stored
 * reference values are qualified; document ids elsewhere in the API are
 * bare.
 */
export function bareDocId(reference: string): string {
	const parts = reference.split('.');
	return parts.length > 2 ? (parts[parts.length - 1] ?? reference) : reference;
}

/**
 * A base64url secret of 32 random bytes — the shape every Facet secret expects
 * (`POSTGRES_PASSWORD`, `FACET_SECRETS_MASTER_KEY`, `FACET_ARTIFACT_GRANT_SECRET`).
 *
 * base64url, not plain base64: the postgres password is embedded in the
 * `DATABASE_URL` userinfo (`postgres://facet:<password>@postgres:5432/facet`),
 * and plain base64's `/` closes the URI authority at that character — the
 * host then parses as garbage and `crystal-pg` raises `bad port`.
 */
export function generateSecret(): string {
	return randomBytes(32).toString('base64url');
}

/**
 * A P-256 private key in PEM form — the `JWT_SIGNING_KEY` the backend reads
 * from the environment. Single-line PEM with `\n` escapes, so it rides in a
 * `.env` value unquoted-newline style the compose loader expands.
 */
export function generateJwtSigningKey(): string {
	const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
	const pem = privateKey.export({ type: 'sec1', format: 'pem' }).toString();
	return pem.trimEnd();
}
