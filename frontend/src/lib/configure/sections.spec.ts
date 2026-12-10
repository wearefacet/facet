// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Unit tests for the Configure section table (Vitest `server` project).
 *
 * The table is the single source of truth for per-section access: the shell
 * load, the sidebar, the command palette, and the per-section route guards
 * all read it. These tests pin the section resolution, the availability
 * filter, and the landing route for the F04-01 cases — an access-only role
 * reaches the shell but sees no schema section, and a role holding nothing
 * gets no landing at all.
 */

import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { setPermissions } from '../permissions.svelte';
import {
	CONFIGURE_SECTIONS,
	availableSections,
	landingRoute,
	sectionById,
	sectionAvailable,
	sectionForPathname
} from './sections';

/** An access steward: role management plus the metadata reads the editor needs. */
const ACCESS_STEWARD = {
	'iam.Roles': ['create', 'update', 'delete', 'read'],
	'iam.Account': ['update', 'read'],
	'core.DocType': ['read'],
	'core.Domain': ['read']
};

/** A schema administrator: `core.DocType` writes, the historical shell key. */
const SCHEMA_ADMIN = {
	'core.DocType': ['update', 'create', 'delete', 'read'],
	'core.Domain': ['update', 'create', 'delete', 'read'],
	'core.Currency': ['update', 'read']
};

/** The admin wildcard. */
const ADMIN = { '*.*': ['*'] };

/** A workspace user: document reads and writes on one domain, no definition
 *  surface and no Configure section key. */
const WORKSPACE_USER = {
	'crm.Company': ['create', 'update', 'delete', 'read']
};

describe('Configure sections', () => {
	// The permission store is browser-only (SSR module state is shared across
	// users), so these tests stub a minimal `window` to exercise the browser
	// branch the Configure shell actually runs in.
	beforeEach(() => vi.stubGlobal('window', {}));
	afterEach(() => {
		// Clear while the stub is live — after the unstub the setter no-ops.
		setPermissions(null);
		vi.unstubAllGlobals();
	});

	it('lists the seven sections in sidebar order', () => {
		expect(CONFIGURE_SECTIONS.map((s) => s.id)).toEqual([
			'domains',
			'apps',
			'access',
			'packages',
			'currencies',
			'audit',
			'platform'
		]);
	});

	it('resolves a pathname to its section', () => {
		expect(sectionForPathname('/Configure/access/roles')?.id).toBe('access');
		expect(sectionForPathname('/Configure/domains/crm')?.id).toBe('domains');
		expect(sectionForPathname('/Configure/platform/indexes')?.id).toBe('platform');
	});

	it('resolves a bare /Configure to no section', () => {
		expect(sectionForPathname('/Configure')).toBeNull();
		expect(sectionForPathname('/Configure/')).toBeNull();
	});

	it('resolves an unknown segment to no section', () => {
		expect(sectionForPathname('/Configure/nope')).toBeNull();
	});

	it('gates each section on its own key', () => {
		setPermissions(ACCESS_STEWARD);
		const access = sectionById('access')!;
		const domains = sectionById('domains')!;
		expect(sectionAvailable(access)).toBe(true);
		expect(sectionAvailable(domains)).toBe(false);
	});

	it('lets an access steward open the shell but hides every other section', () => {
		setPermissions(ACCESS_STEWARD);
		expect(availableSections().map((s) => s.id)).toEqual(['access']);
		expect(landingRoute()).toBe('/Configure/access/roles');
	});

	it('gives a schema admin the schema, packages, and currency sections, not access', () => {
		setPermissions(SCHEMA_ADMIN);
		// The packages section gates on `create core.Domain` — the same key
		// the schema admin already holds for the domain surfaces.
		expect(availableSections().map((s) => s.id)).toEqual(['domains', 'packages', 'currencies']);
		expect(landingRoute()).toBe('/Configure/domains');
	});

	it('gives the wildcard admin every section', () => {
		setPermissions(ADMIN);
		expect(availableSections().map((s) => s.id)).toEqual(CONFIGURE_SECTIONS.map((s) => s.id));
		expect(landingRoute()).toBe('/Configure/domains');
	});

	it('gives a workspace user no Configure section at all', () => {
		setPermissions(WORKSPACE_USER);
		expect(availableSections()).toEqual([]);
		expect(landingRoute()).toBeNull();
	});

	it('gives a role with no manifest no landing', () => {
		setPermissions(null);
		expect(availableSections()).toEqual([]);
		expect(landingRoute()).toBeNull();
	});
});
