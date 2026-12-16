// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { VisibleTagsMap } from './roleTags.js';

/**
 * The document content shapes the Configure access pages read from
 * `iam.Account`, `iam.Roles`, and `iam.RoleTemplate`. One home instead of a
 * private copy per route file — the fields are optional because every
 * consumer reads only the slice it renders.
 */

/** Content of an `iam.Account` document (the fields the access pages read). */
export interface AccountContent {
	email?: string;
	name?: string;
	status?: string;
	roles?: string[];
	default_role?: string | null;
}

/**
 * The closed `connectivity` vocabulary — the programmatic channels an
 * `iam.Roles.connectivity` entry may name. Mirrors the backend hook and
 * `data/seeds/iam.Roles/definition.yml`.
 */
export const CONNECTIVITY_CHANNELS = ['mcp', 'webhook', 'api', 'assistant'] as const;

/**
 * Provenance for a custom role that came from templates — the server writes
 * it when a composed role is detached (`RBAC::RoleComposition.detach`).
 * `revisions` holds each template's last-mutation ULID at detach time; the
 * UI compares it against the template's current `meta.mid` to show
 * "changed since".
 */
export interface RoleDerivedFrom {
	refs?: string[];
	revisions?: Record<string, string>;
	detached_at?: string;
	detached_by?: string;
}

/** Content of an `iam.Roles` document (the fields the access pages read). */
export interface RoleContent {
	name?: string;
	/** Authority level (0–100); required by the doctype. */
	level?: number;
	description?: string;
	/**
	 * Per-doctype field-tag visibility (map form): a field is emitted to
	 * this role only when all its tags sit in the effective set of the
	 * doctype's matching entries. The legacy array form is normalised to
	 * the `*.*` entry on read.
	 */
	visible_tags?: VisibleTagsMap;
	/** Programmatic channels the role may use (closed vocabulary: mcp, webhook, api, assistant). */
	connectivity?: string[];
	assistant_token_budget?: number | null;
	/** Ordered template names the role follows. Non-empty ⇒ composed. */
	template_refs?: string[];
	/** Server-written provenance after a detach (custom roles only). */
	derived_from?: RoleDerivedFrom | null;
}

/** The package origin a marketplace importer records on a shipped template. */
export interface RoleTemplateSource {
	package?: string;
	version?: string;
}

/** Content of an `iam.RoleTemplate` document. */
export interface RoleTemplateContent {
	/** Unique, immutable, `^[a-z][a-z0-9_]*$` — also the document id tail. */
	name?: string;
	/** Display name ("Sales rep"). */
	label?: string;
	/** The concern the template grants and its justification. */
	description?: string;
	/** The same line shape as a role's `permissions`. */
	permissions?: unknown[];
	visible_tags?: VisibleTagsMap;
	/** Set by the package importer; absent for a template authored in the app. */
	source?: RoleTemplateSource | null;
}
