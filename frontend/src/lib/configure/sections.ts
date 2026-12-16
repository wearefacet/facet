// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * The Configure shell's section table — one row per top-level section of
 * `/Configure/*`, with the single permission key that opens it.
 *
 * The shell is URL-driven: any `/Configure/*` path renders it. Each section
 * groups pages that share one backend concern, and each concern has its own
 * gate on the server. This table mirrors that split on the client so the
 * shell, the sidebar, the command palette, and the per-section route guards
 * all read one source of truth.
 *
 * A section is available when the active role holds its key. The shell
 * redirects to `/` only when **no** section is available; a typed URL under a
 * section the role lacks is refused by that section's own `+layout.ts` guard
 * (`requireSection` in `sectionGuards.ts`). This is the F04-01 fix: "manage
 * access" no longer implies "change every doctype schema".
 *
 * Two entry forms share one section table:
 *
 * - The store forms (`sectionAvailable`, `availableSections`,
 *   `landingRoute`) read the live permission store through `can()`. Browser
 *   components use them — the Configure sidebar, the command palette, and
 *   the live app's nav panel. They carry the preview overlay, and a role
 *   switch re-filters them without a reload.
 * - The manifest forms (`sectionAvailableInManifest`,
 *   `availableSectionsInManifest`, `landingRouteInManifest`) check an
 *   explicit manifest — the pure, store-free core. The route loads use them
 *   with the manifest forwarded through `parent()` data
 *   (`data.permissions`): the store is browser-only, so a store-based load
 *   check would refuse every full-page load on the server (F01-N1). The
 *   same loads pass the instance feature flags (`data.packagesEnabled`) —
 *   a section that names a feature (the packages section) exists only when
 *   the installation configured it.
 *
 * The keys are UI hints, not a security boundary — every backend route
 * re-checks its own grant. See `permissions.svelte.ts` for the matcher.
 */

import type { PermissionManifest } from '$lib/navModel';
import { can, canInManifest } from '$lib/permissions.svelte.js';
import { featureEnabled, type ConfigureFeatures } from '$lib/features.svelte.js';

/** The stable section ids — each is also the first URL segment under `/Configure`. */
export type ConfigureSectionId =
	| 'domains'
	| 'apps'
	| 'access'
	| 'currencies'
	| 'packages'
	| 'audit'
	| 'platform';

/** The landing routes of the Configure sections — the closed set the shell and
 *  the sidebar navigate to. Typed as a union so `resolve()` accepts it. */
export type ConfigureLanding =
	| '/Configure/domains'
	| '/Configure/apps'
	| '/Configure/access/roles'
	| '/Configure/currencies'
	| '/Configure/packages'
	| '/Configure/audit'
	| '/Configure/platform/settings';

/** One Configure section: its id, its gate, and its landing route. */
export interface ConfigureSection {
	/** Stable id — also the first URL segment under `/Configure`. */
	id: ConfigureSectionId;
	/** The qualified doctype (or `*.*` wildcard) the section gates on. */
	doctype: string;
	/** The action required on `doctype`. */
	action: string;
	/** Where the section lands when the shell or the sidebar opens it. */
	landing: ConfigureLanding;
	/** The instance feature the section needs beside the role key. A section
	 *  with a feature exists only when the installation configured it — the
	 *  flag rides `GET /Api/iam/me` (`packages.enabled`) and the route loads
	 *  forward it as `data.packagesEnabled`. Fail-closed: an unset flag
	 *  keeps the section hidden. */
	feature?: keyof ConfigureFeatures;
}

/**
 * The sections, in sidebar order.
 *
 * - `domains` — the schema surfaces (domains, doctypes, views, grants): a
 *   `core.DocType` write, the historical shell gate.
 * - `apps` — app registration and credentials: an `app.App` write.
 * - `access` — roles, assignments, accounts: an `iam.Roles` write. The
 *   access steward also needs `read core.DocType` and `read core.Domain` to
 *   render the role editor's doctype registry (metadata reads, no schema
 *   write — see `doc/backend/rbac.md` → Configure sections).
 * - `currencies` — the `core.Currency` catalogue: a `core.Currency` write.
 * - `packages` — the marketplace packages surface: a `core.Domain` create
 *   beside the instance feature (`packages.registry_url` set — an instance
 *   with no registry ships the whole concern inert, the backend routes
 *   answer `404`).
 * - `audit` — the global audit log: an admin wildcard read (the backend's
 *   global mode requires `read *.*`, see `src/audit/list.cr`).
 * - `platform` — operator surfaces (settings, indexes, maintenance,
 *   artifacts): an admin wildcard read.
 */
export const CONFIGURE_SECTIONS: readonly ConfigureSection[] = [
	{ id: 'domains', doctype: 'core.DocType', action: 'update', landing: '/Configure/domains' },
	{ id: 'apps', doctype: 'app.App', action: 'update', landing: '/Configure/apps' },
	{ id: 'access', doctype: 'iam.Roles', action: 'update', landing: '/Configure/access/roles' },
	{
		id: 'packages',
		doctype: 'core.Domain',
		action: 'create',
		landing: '/Configure/packages',
		feature: 'packages'
	},
	{
		id: 'currencies',
		doctype: 'core.Currency',
		action: 'update',
		landing: '/Configure/currencies'
	},
	{ id: 'audit', doctype: '*.*', action: 'read', landing: '/Configure/audit' },
	{ id: 'platform', doctype: '*.*', action: 'read', landing: '/Configure/platform/settings' }
] as const;

/** The section with this id, or `undefined`. */
export function sectionById(id: string): ConfigureSection | undefined {
	return CONFIGURE_SECTIONS.find((section) => section.id === id);
}

/**
 * The section a pathname belongs to. A bare `/Configure` (or `/Configure/`)
 * resolves to `null` — the landing page picks the first available section.
 * An unknown first segment also resolves to `null` (SvelteKit's 404 handles a
 * genuinely unknown path).
 */
export function sectionForPathname(pathname: string): ConfigureSection | null {
	const segment = pathname.split('/').filter(Boolean)[1];
	if (!segment) return null;
	return sectionById(segment) ?? null;
}

/** True when the section's instance feature (if it names one) is configured —
 *  the live-store form the browser components use. */
export function sectionConfigured(section: ConfigureSection): boolean {
	return !section.feature || featureEnabled(section.feature);
}

/** True when the section's instance feature (if it names one) is configured
 *  in the given flag set — the pure form the route loads use. Fail-closed:
 *  a section with a feature and no flag set reads as unconfigured. */
export function sectionConfiguredIn(
	section: ConfigureSection,
	features: ConfigureFeatures | null | undefined
): boolean {
	return !section.feature || features?.[section.feature] === true;
}

/** True when the section's key is held by the active role and the instance
 *  configured its feature. */
export function sectionAvailable(section: ConfigureSection): boolean {
	return sectionConfigured(section) && can(section.doctype, section.action);
}

/** The sections the active role may open, in sidebar order. */
export function availableSections(): ConfigureSection[] {
	return CONFIGURE_SECTIONS.filter(sectionAvailable);
}

/**
 * The route the Configure shell lands on: the first available section's
 * landing, or `null` when the role holds no section at all.
 */
export function landingRoute(): ConfigureLanding | null {
	return availableSections()[0]?.landing ?? null;
}

// ── Manifest forms — the route loads' entry points ──────────────────────
// The permission store is browser-only: module-level `$state` on the server
// is shared by concurrent SSR requests, so it reads as null there (and a
// server-side write would leak one account's manifest into another
// account's HTML). The load functions therefore pass the request's own
// manifest — `data.permissions` from `parent()` — to the pure forms below.
// Fail-closed: a null manifest (unauthenticated, or a payload without one)
// opens nothing.

/** True when the section's key is held by the given manifest and the
 *  instance configured its feature. */
export function sectionAvailableInManifest(
	manifest: PermissionManifest | null | undefined,
	section: ConfigureSection,
	features?: ConfigureFeatures | null
): boolean {
	return (
		sectionConfiguredIn(section, features) &&
		canInManifest(manifest, section.doctype, section.action)
	);
}

/** The sections the manifest's role may open, in sidebar order, limited to
 *  the instance features the flag set turns on. */
export function availableSectionsInManifest(
	manifest: PermissionManifest | null | undefined,
	features?: ConfigureFeatures | null
): ConfigureSection[] {
	return CONFIGURE_SECTIONS.filter((section) =>
		sectionAvailableInManifest(manifest, section, features)
	);
}

/**
 * The route the Configure shell lands on for the manifest's role: the first
 * available section's landing, or `null` when it holds no section at all.
 */
export function landingRouteInManifest(
	manifest: PermissionManifest | null | undefined,
	features?: ConfigureFeatures | null
): ConfigureLanding | null {
	return availableSectionsInManifest(manifest, features)[0]?.landing ?? null;
}
