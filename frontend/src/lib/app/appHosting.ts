// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Pure helpers for automatic app addresses.
 *
 * The backend mirrors these rules in `Facet::App::Address` (`src/app/address.cr`)
 * and derives the same hosts and origins from `app_hosting.domains`. A template
 * has exactly one `*` in a subdomain label; the app slug replaces it. An exact
 * hostname listed in `exceptions` stays out of the automatic set.
 */

import type { AppContent, AppHostingConfig, AppHostingDomain } from './appTypes';

/** DNS-safe single label: lowercase letters, digits, and inner hyphens. */
export const SLUG_PATTERN = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/;
export const SLUG_MAX_LENGTH = 63;

export function isValidSlug(slug: string): boolean {
	return slug.length > 0 && slug.length <= SLUG_MAX_LENGTH && SLUG_PATTERN.test(slug);
}

function exceptionsOf(domain: AppHostingDomain): Set<string> {
	return new Set((domain.exceptions ?? []).map((value) => value.trim().toLowerCase()));
}

/** The hostname one template produces for `slug`, or null for an exception or bad slug. */
export function automaticHostFor(domain: AppHostingDomain, slug: string): string | null {
	if (!isValidSlug(slug)) return null;
	const host = domain.host_pattern.replace('*', slug).toLowerCase();
	if (exceptionsOf(domain).has(host)) return null;
	return host;
}

/** The origin one template produces for `slug`, or null for an exception or bad slug. */
export function automaticOriginFor(domain: AppHostingDomain, slug: string): string | null {
	const host = automaticHostFor(domain, slug);
	if (!host) return null;
	const port = domain.port != null ? `:${domain.port}` : '';
	return `${domain.scheme}://${host}${port}`;
}

/** Every automatic hostname for `slug`, in config order, without duplicates. */
export function deriveAutomaticHosts(config: AppHostingConfig, slug: string): string[] {
	const seen = new Set<string>();
	const out: string[] = [];
	for (const domain of config) {
		const host = automaticHostFor(domain, slug);
		if (host && !seen.has(host)) {
			seen.add(host);
			out.push(host);
		}
	}
	return out;
}

/** Every automatic origin for `slug`, in config order, without duplicates. */
export function deriveAutomaticOrigins(config: AppHostingConfig, slug: string): string[] {
	const seen = new Set<string>();
	const out: string[] = [];
	for (const domain of config) {
		const origin = automaticOriginFor(domain, slug);
		if (origin && !seen.has(origin)) {
			seen.add(origin);
			out.push(origin);
		}
	}
	return out;
}

function normalizeOrigin(value: string): string {
	const trimmed = value.trim();
	try {
		const u = new URL(trimmed);
		return `${u.protocol}//${u.host}`;
	} catch {
		return trimmed.toLowerCase();
	}
}

/** Remove automatic origins from a stored origin or redirect-domain list. */
export function stripAutomaticOrigins(values: string[] | undefined, automatic: string[]): string[] {
	const auto = new Set(automatic.map(normalizeOrigin));
	return (values ?? []).filter((value) => !auto.has(normalizeOrigin(value)));
}

/** Remove automatic hostnames from a stored hostname list. */
export function stripAutomaticHosts(values: string[] | undefined, automatic: string[]): string[] {
	const auto = new Set(automatic.map((value) => value.trim().toLowerCase()));
	return (values ?? []).filter((value) => !auto.has(value.trim().toLowerCase()));
}

/** The automatic origins an app has; a `no_asset` app has none. */
export function automaticOriginsForApp(
	app: Pick<AppContent, 'slug' | 'no_asset'>,
	config: AppHostingConfig
): string[] {
	return app.no_asset ? [] : deriveAutomaticOrigins(config, app.slug);
}

/** The origin form of a custom host (the stored value is a bare hostname). */
export function customHostOrigin(host: string | undefined): string | null {
	const trimmed = host?.trim().toLowerCase();
	return trimmed ? `https://${trimmed}` : null;
}

/**
 * The app's primary address: the first automatic origin when configured, else
 * the custom host. `no_asset` apps never have one.
 */
export function primaryAppOrigin(
	app: Pick<AppContent, 'slug' | 'host' | 'no_asset'>,
	config: AppHostingConfig
): string | null {
	if (app.no_asset) return null;
	const automatic = deriveAutomaticOrigins(config, app.slug);
	if (automatic.length > 0) return automatic[0];
	return customHostOrigin(app.host);
}
