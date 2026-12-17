// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { LayoutLoad } from './$types';
import { buildNavModel } from '$lib/navModel';
import type { NavDomain } from '$lib/navTypes';
import { setPermissions, setScopes, setVisibleTags } from '$lib/permissions.svelte';
import { setFeatures } from '$lib/features.svelte';
import { setExpiresAt } from '$lib/session.svelte';
import { setRole } from '$lib/role.svelte';
import { DocumentDataDriver } from '$lib/datasource/DocumentDriver';
import { isPreviewActive } from '$lib/previewSession.svelte';

/**
 * Universal root layout load.
 *
 * Hydrates the client-side permission/expiry stores from the session resolved
 * by `handleAuth` (forwarded via `+layout.server.ts`), then builds the live nav
 * model.
 *
 * This load intentionally reads **no** `url`/`params` properties. Per SvelteKit's
 * dependency tracking, accessing `url` would cause this load to re-run on every
 * navigation — re-fetching the nav model and producing the tab-switch flicker.
 * The session itself is validated in `hooks.server.ts` (on every server
 * request), not here, so client-side navigations stay instant.
 *
 * Preview overlay: when a preview capability token is active (issued by the
 * Builder Preview toggle), the regular permission manifest from `data` is
 * suppressed — preview's `Principal::Preview` authorises every read on the
 * bound draft's doctypes, so manifest filtering would hide them incorrectly.
 * The store is browser-only (`setPreviewSession` is a no-op on the server):
 * the client hydrates it from `sessionStorage`/cookie at module init, and SSR
 * reads the hook's request-scoped `data.previewSession` instead. Never
 * re-inject the cookie value into the store from here — a server-side write
 * would poison the shared module state across concurrent SSR requests, and a
 * client-side write from stale serialized `data` could resurrect an ended
 * preview.
 */
export const load: LayoutLoad = async ({ data, fetch }) => {
	setExpiresAt(data.expiresAt);
	setRole(data.activeRole, data.availableRoles);

	// Server-side preview mirror: the store is always null on the server, so a
	// full page load during preview derives the state from the hook's fresh
	// cookie-read session instead. Client-side, the store hydrated at module
	// init is the source of truth. Serialized `data` can outlive the token, so
	// freshness is re-checked before trusting it.
	const ssrPreview =
		typeof window === 'undefined' &&
		data.previewSession !== null &&
		data.previewSession !== undefined &&
		data.previewSession.expiresAt > Math.floor(Date.now() / 1000);
	const preview = isPreviewActive() || ssrPreview;
	const effectivePermissions = preview ? undefined : (data.permissions ?? undefined);
	if (!preview) setPermissions(data.permissions);
	setScopes(data.scopes);
	// Field-tag visibility (B-176). Set unconditionally: the predicate
	// fail-opens under a preview session, mirroring `can()`.
	setVisibleTags(data.visibleTags);
	// Instance feature flags (fail-closed): the marketplace packages section
	// exists only when the installation configured a registry. Browser-only
	// write, like the stores above.
	setFeatures({ packages: data.packagesEnabled });

	// Skip nav model build for unauthenticated requests (e.g. /login) — the
	// backend returns 401 for API calls without a valid session, and
	// DocumentDataSource would throw instead of returning empty. A roleless
	// account (B-120) is authenticated but has no workspace — the layout
	// renders `NoRoleScreen`, so its nav model is not built either.
	let domains: NavDomain[] = [];
	if (data.authenticated && (data.availableRoles?.length ?? 0) > 0) {
		// SSR-safe driver: pass SvelteKit's `event.fetch` so relative URLs resolve
		// during server-side rendering (full page load).
		const ssrDriver = new DocumentDataDriver('', fetch);
		// SSR-only preview mirror: the store is null on the server, so the SSR
		// nav build would hide the bound draft. Forward the hook's cookie-read
		// session (freshness already checked in `ssrPreview` above).
		const navOptions = ssrPreview ? { previewSession: data.previewSession } : undefined;
		domains = await buildNavModel(ssrDriver, effectivePermissions, navOptions);
	}

	return {
		domains,
		account: data.account,
		activeRole: data.activeRole,
		availableRoles: data.availableRoles,
		authenticated: data.authenticated,
		// Workspace-assistant availability (`me.assistant.access`), forwarded
		// for the dock mount + top-bar toggle gating in `+layout.svelte`, and
		// the configured assistant display name (`me.assistant.name`) every
		// assistant surface renders. `assistantConfigured` (`me.assistant
		// .configured`) reports whether an API key resolves installation-wide —
		// false keeps the dock visible but disables conversation creation.
		assistantAccess: data.assistantAccess,
		assistantConfigured: data.assistantConfigured ?? false,
		assistantName: data.assistantName ?? 'Assistant',
		// Whether the installation configured the marketplace packages
		// concern (`me.packages.enabled`). Forwarded so the Configure shell
		// gate and the packages section guard read it from `parent()` data —
		// the features store is browser-only (F01-N1), like the manifest.
		packagesEnabled: data.packagesEnabled ?? false,
		// Automatic app address templates (`me.app_hosting`). Forwarded through
		// `parent()` data so the app detail pages derive the same addresses as
		// the backend without reading the config file.
		appHosting: data.appHosting ?? [],
		// The active role's permission manifest, forwarded from the server load.
		// SvelteKit builds `parent()` data from the ancestor **universal** loads'
		// returns only — a server load's data reaches descendants solely when the
		// universal load in the same layout forwards it. The Configure shell gate
		// and the per-section guards read the manifest from here
		// (`data.permissions`) because the permission store is browser-only
		// (F01-N1). Universal-load returns are never serialized — the client
		// re-runs them — so this forwarding costs no payload bytes.
		permissions: data.permissions,
		// The active role's connectivity channels (`me.connectivity`) — the
		// per-role programmatic-channel list the affordance gates read.
		connectivity: data.connectivity ?? []
	};
};
