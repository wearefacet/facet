// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * The app's data cross-section — the `GET /Api/iam/apps/:slug/discovery`
 * payload and its types.
 *
 * One answer carries everything an agent needs to build against one app:
 * the effective permission manifest (grant ∩ role, the same shape
 * `/Api/iam/me` answers for an app credential), the app's declared grants
 * with their per-role activity, and the doctype definitions the effective
 * scope reaches — fields the role cannot see removed, named actions cut to
 * the granted ones. The endpoint answers `404` when the credential cannot
 * open the app and `422` for a `role` the account does not hold.
 */

/** The app block: the launcher's public projection. No OAuth registration fields. */
export interface DiscoveryApp {
	id: string;
	slug: string;
	display_name: string;
	description: string | null;
}

/** One declared grant action with its per-role activity. */
export interface DiscoveryGrantAction {
	name: string;
	/** The app demands this action — a role without it cannot open the app. */
	required: boolean;
	/** True when the caller's effective scope permits the action at the target. */
	active: boolean;
}

/** One declared grant of the app. */
export interface DiscoveryGrant {
	target: string;
	actions: DiscoveryGrantAction[];
}

/** One named argument of a doctype action. */
export interface DiscoveryActionArg {
	type: string;
	required?: boolean;
	default?: unknown;
	values?: string[];
	min?: number;
	max?: number;
	/** Qualified doctype id of a reference argument, e.g. `crm.Company`. */
	target?: string;
	collection?: boolean;
}

/** One named action of a doctype — only the granted ones appear. */
export interface DiscoveryAction {
	args: Record<string, DiscoveryActionArg>;
	event_name?: string;
}

/** One field of a doctype, visible to the role. */
export interface DiscoveryField {
	type: string;
	required: boolean;
	collection: boolean;
	read_only?: boolean;
	write_only?: boolean;
	unique?: boolean;
	title?: string;
	description?: string;
	default?: unknown;
	min?: number;
	max?: number;
	/** Qualified doctype id of a reference field, e.g. `crm.Company`. */
	target?: string;
	values?: string[];
	mode?: string;
	ttl_seconds?: number;
	/** Sub-fields of an `object` field. Present on filtered answers only. */
	properties?: Record<string, DiscoveryField>;
	/** The element schema of a collection field. Present on filtered answers only. */
	items?: DiscoveryField;
	/** The value schema of a dictionary field. Present on filtered answers only. */
	dictionary_value?: DiscoveryField;
}

/** One child relation of a doctype. */
export interface DiscoveryChild {
	doctype: string;
}

/** One sidecar segment of a doctype. */
export interface DiscoverySidecar {
	doctype: string;
	column: string;
}

/** One named scope of a doctype. Aliases stay aliases — never resolved. */
export interface DiscoveryScope {
	description?: string;
	where: Record<string, unknown>;
}

/** One doctype definition, cut to what the role may see and do. */
export interface DiscoveryDoctype {
	description: string | null;
	fields: Record<string, DiscoveryField>;
	actions: Record<string, DiscoveryAction>;
	children: Record<string, DiscoveryChild>;
	member_of: string | null;
	sidecars: Record<string, DiscoverySidecar>;
	scopes: Record<string, DiscoveryScope>;
}

/** The `GET /Api/iam/apps/:slug/discovery` response. */
export interface Discovery {
	app: DiscoveryApp;
	/** The qualified role reference the payload was built for, e.g. `iam.Roles.sales`. */
	role: string;
	/** The effective permission manifest — key → action names. */
	permissions?: Record<string, string[]>;
	/** Scope aliases per manifest key and action — `[]` means unrestricted. */
	scopes?: Record<string, Record<string, string[]>>;
	/** The app's declared grants with their per-role activity. */
	grants: DiscoveryGrant[];
	/** The reachable doctype definitions, keyed by qualified `domain.Doctype` id. */
	doctypes: Record<string, DiscoveryDoctype>;
}

/** Options of `FacetClient.discovery`. */
export interface DiscoveryOptions {
	/**
	 * Ask for a role other than the credential's active one — a qualified
	 * reference (`iam.Roles.sales`) the account must hold. An app-scoped
	 * credential (app token, app-owned key) pins its own role and must not
	 * send one.
	 */
	role?: string;
}
