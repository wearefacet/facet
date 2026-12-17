// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Pure draft and patch helpers for the app Settings tab.
 *
 * The draft holds only custom origins and redirect domains. Automatic addresses
 * come from `app_hosting.domains` and are derived again on load and on the
 * backend, so they never enter the stored lists through this form.
 */

import type { AppContent, AppHostingConfig } from './appTypes';
import {
	composeRedirectUris,
	redirectDomainsOf,
	redirectPathOf,
	DEFAULT_REDIRECT_PATH
} from './appValidation';
import { deriveAutomaticOrigins, stripAutomaticOrigins } from './appHosting';

export interface AppSettingsDraft {
	name: string;
	description: string;
	clientType: 'public' | 'confidential';
	serviceRoleId: string;
	redirectDomains: string[];
	redirectPath: string;
	allowedOrigins: string[];
	compatibleRoles: string[];
	noLauncher: boolean;
	noAsset: boolean;
	host: string;
	assistantEnabled: boolean;
	assistantPrompt: string;
}

export type SettingsSectionId =
	| 'identity'
	| 'authentication'
	| 'address'
	| 'origins'
	| 'launcher'
	| 'assistant';

const SECTION_ORDER: SettingsSectionId[] = [
	'identity',
	'authentication',
	'address',
	'origins',
	'launcher',
	'assistant'
];

const FIELD_SECTION: Record<string, SettingsSectionId> = {
	name: 'identity',
	description: 'identity',
	client_type: 'authentication',
	service_role_id: 'authentication',
	host: 'address',
	redirect_uris: 'origins',
	allowed_origins: 'origins',
	compatible_roles: 'launcher',
	no_launcher: 'launcher',
	no_asset: 'launcher',
	assistant_enabled: 'assistant',
	assistant_prompt: 'assistant'
};

/** Build the editable draft from a loaded app document. */
export function settingsDraftFromApp(
	app: AppContent,
	appHosting: AppHostingConfig
): AppSettingsDraft {
	const automatic = app.no_asset ? [] : deriveAutomaticOrigins(appHosting, app.slug);
	const redirectUris = app.redirect_uris ?? [];
	return {
		name: app.name ?? '',
		description: app.description ?? '',
		clientType: app.client_type ?? 'public',
		serviceRoleId: app.service_role_id ?? '',
		redirectDomains: stripAutomaticOrigins(redirectDomainsOf(redirectUris), automatic),
		redirectPath: redirectPathOf(redirectUris),
		allowedOrigins: stripAutomaticOrigins(app.allowed_origins ?? [], automatic),
		compatibleRoles: [...(app.compatible_roles ?? [])],
		noLauncher: app.no_launcher ?? false,
		noAsset: app.no_asset ?? false,
		host: app.host ?? '',
		assistantEnabled: app.assistant_enabled ?? false,
		assistantPrompt: app.assistant_prompt ?? ''
	};
}

function sameJson(a: unknown, b: unknown): boolean {
	return JSON.stringify(a) === JSON.stringify(b);
}

/**
 * Build the minimal flat PATCH for the current draft. Only changed fields are
 * present. Clearing `host` or `description` sends `null` (JSON Merge Patch
 * removal). Turning `no_asset` on clears a stored host in the same patch so
 * the backend hook sees a valid merged document.
 */
export function buildSettingsPatch(
	app: AppContent,
	draft: AppSettingsDraft,
	appHosting: AppHostingConfig
): Record<string, unknown> {
	const baseline = settingsDraftFromApp(app, appHosting);
	const patch: Record<string, unknown> = {};

	const name = draft.name.trim();
	if (name !== baseline.name) patch.name = name;

	if (draft.description !== baseline.description) {
		patch.description = draft.description.trim() === '' ? null : draft.description;
	}

	if (draft.clientType !== baseline.clientType) patch.client_type = draft.clientType;

	if (draft.serviceRoleId !== baseline.serviceRoleId) {
		patch.service_role_id = draft.serviceRoleId.trim() === '' ? null : draft.serviceRoleId;
	}

	const host = draft.host.trim();
	if (draft.noAsset) {
		if (app.host) patch.host = null;
	} else if (host !== baseline.host.trim()) {
		patch.host = host === '' ? null : host;
	}

	const currentAutomatic = draft.noAsset ? [] : deriveAutomaticOrigins(appHosting, app.slug);
	const redirectDomains = stripAutomaticOrigins(draft.redirectDomains, currentAutomatic);
	const redirectPath = draft.redirectPath.trim() || DEFAULT_REDIRECT_PATH;
	const nextRedirectUris = composeRedirectUris(redirectDomains, redirectPath);
	const baselineRedirectUris = composeRedirectUris(baseline.redirectDomains, baseline.redirectPath);
	if (!sameJson(nextRedirectUris, baselineRedirectUris)) {
		patch.redirect_uris = nextRedirectUris;
	}

	const allowedOrigins = stripAutomaticOrigins(draft.allowedOrigins, currentAutomatic);
	if (!sameJson(allowedOrigins, baseline.allowedOrigins)) {
		patch.allowed_origins = allowedOrigins;
	}

	if (!sameJson(draft.compatibleRoles, baseline.compatibleRoles)) {
		patch.compatible_roles = [...draft.compatibleRoles];
	}

	if (draft.noLauncher !== baseline.noLauncher) patch.no_launcher = draft.noLauncher;
	if (draft.noAsset !== baseline.noAsset) patch.no_asset = draft.noAsset;

	if (draft.assistantEnabled !== baseline.assistantEnabled) {
		patch.assistant_enabled = draft.assistantEnabled;
	}
	if (draft.assistantPrompt !== baseline.assistantPrompt) {
		patch.assistant_prompt = draft.assistantPrompt;
	}

	return patch;
}

/** The Settings sections touched by a patch, in page order. */
export function settingsChangedSections(patch: Record<string, unknown>): SettingsSectionId[] {
	const touched = new Set<SettingsSectionId>();
	for (const key of Object.keys(patch)) {
		const section = FIELD_SECTION[key];
		if (section) touched.add(section);
	}
	return SECTION_ORDER.filter((section) => touched.has(section));
}
