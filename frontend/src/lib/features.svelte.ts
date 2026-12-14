// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Reactive instance-feature store for the frontend.
 *
 * Some Configure surfaces exist only when the installation configured them —
 * the marketplace packages concern needs a `packages.registry_url`. The
 * backend reports those flags on every `/Api/iam/me` response
 * (`packages.enabled`), `handleAuth` copies them into `event.locals`
 * (fail-closed), and the root layout load hydrates this store so the browser
 * components (the Configure sidebar, the command palette, the landing page)
 * filter without a reload.
 *
 * The flags are instance-static — they change only with a redeploy — so
 * unlike the permission store nothing re-hydrates them after a role switch.
 *
 * Reads and writes are gated on the browser, mirroring
 * `permissions.svelte.ts`: module-level state on the server is shared across
 * concurrent SSR requests. During SSR every flag reads `false`
 * (fail-closed) and the universal layout load re-runs in the browser during
 * hydration before components render. Route loads never read this store —
 * the Configure shell gate and section guards take the flags as an argument
 * (`data.packagesEnabled` forwarded through `parent()`), so a server-side
 * load check stays correct (F01-N1).
 */

export interface ConfigureFeatures {
	/** The marketplace packages surface — `packages.registry_url` non-empty. */
	packages?: boolean;
}

let features: ConfigureFeatures = $state({});

export function setFeatures(next: ConfigureFeatures | null | undefined): void {
	if (typeof window === 'undefined') return;
	features = { packages: next?.packages === true };
}

/** True when the named instance feature is configured. Fail-closed: an
 *  un-hydrated store (SSR) reads every flag as off. */
export function featureEnabled(name: keyof ConfigureFeatures): boolean {
	if (typeof window === 'undefined') return false;
	return features[name] === true;
}
