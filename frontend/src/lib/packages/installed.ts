// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { DocumentDataDriver } from '$lib/datasource/DocumentDriver';

/**
 * The installed-package rows behind the marketplace's Installed tab —
 * read straight from the `core.InstalledPackage` records through the data
 * driver, unfiltered: the browser's tabs render the live installs only and
 * leave an uninstalled record to its server-side audit trail.
 */
export interface InstalledRow {
	name: string;
	version: string;
	publisher: string;
	status: string;
	/** The provided → live target map the install landed under. */
	domainMap: Record<string, string>;
	/** The surfaces the install created — the Uninstall dialog's teardown list. */
	surfaces: { kind: string; id: string }[];
}

/** Loads the installed rows, sorted by name. */
export async function loadInstalledPackages(driver: DocumentDataDriver): Promise<InstalledRow[]> {
	const response = await driver
		.domain('core')
		.doctype<Record<string, unknown>>('InstalledPackage')
		.list({ sort: ['name'], items: 200 });
	return response.data.map((item) => {
		const d = item.data;
		return {
			name: String(d['name'] ?? ''),
			version: String(d['package_version'] ?? ''),
			publisher: String(d['publisher'] ?? ''),
			status: String(d['status'] ?? 'installed'),
			domainMap: asStringMap(d['domain_map']),
			surfaces: asSurfaces(d['surfaces'])
		};
	});
}

function asStringMap(value: unknown): Record<string, string> {
	if (!value || typeof value !== 'object') return {};
	const out: Record<string, string> = {};
	for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
		if (typeof v === 'string') out[k] = v;
	}
	return out;
}

function asSurfaces(value: unknown): { kind: string; id: string }[] {
	if (!Array.isArray(value)) return [];
	return value
		.filter(
			(s): s is { kind: string; id: string } =>
				!!s &&
				typeof s === 'object' &&
				typeof (s as { kind?: unknown }).kind === 'string' &&
				typeof (s as { id?: unknown }).id === 'string'
		)
		.map((s) => ({ kind: s.kind, id: s.id }));
}
