// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Unit tests for the RBAC matcher — the pure `canInManifest` helper and the
 * store-backed `can` / `canScope` gates (Node env, Vitest `server` project).
 *
 * The fixtures mirror the shape the backend's `build_permission_manifest`
 * emits, including the reserved `*.*.except.<action>` keys that carry the
 * per-action fold of the role's wildcard `except` carve-outs. The
 * wildcard-with-except case is the B-81 regression: a role like the seeded
 * `editor` holds `*.* → [create, update, delete, read]` plus carve-outs, and
 * every matcher here must grant through the `*.*` fallback for doctypes the
 * carve-outs do not subtract for that action (the B-85 regression — a single
 * union key hid the editor's Webhook create grant).
 */

import { describe, it, expect, afterEach, vi } from 'vitest';
import {
	canInManifest,
	can,
	canScope,
	canScopeInManifest,
	fieldVisible,
	fieldVisibleInTags,
	getPermissions,
	getVisibleTagsMap,
	setPermissions,
	setVisibleTags
} from './permissions.svelte';

/**
 * The preview overlay in `permissions.svelte` reads `isPreviewActive()` from
 * the preview-session store — whose `$state` write is browser-only (a
 * server-side write poisons shared module state), so the Node tests drive
 * the preview state through this mock instead of `setPreviewSession`.
 */
const previewState = vi.hoisted(() => ({ active: false }));
vi.mock('./previewSession.svelte', async (importActual) => {
	const actual = await importActual<typeof import('./previewSession.svelte')>();
	return { ...actual, isPreviewActive: () => previewState.active };
});

/**
 * The seeded-editor shape: four wildcard lines whose carve-outs differ per
 * action, the `$mine` re-grants on the definition surfaces and `core.Webhook`
 * (B-76 arbitration), and the per-action fold under the reserved keys.
 */
const EDITOR_MANIFEST = {
	'*.*': ['create', 'update', 'delete', 'read'],
	'core.Domain': ['update', 'delete'],
	'core.DocType': ['create', 'update', 'delete'],
	'core.Webhook': ['read', 'update', 'delete'],
	'*.*.except.create': [
		'core.DocType',
		'core.DocumentView',
		'core.DomainEditor',
		'core.SystemSettings',
		'iam.OIDCProvider'
	],
	'*.*.except.update': [
		'core.Domain',
		'core.DocType',
		'core.DocumentView',
		'core.DomainEditor',
		'core.SystemSettings',
		'iam.OIDCProvider',
		'core.Webhook'
	],
	'*.*.except.delete': [
		'core.Domain',
		'core.DocType',
		'core.DocumentView',
		'core.DomainEditor',
		'core.SystemSettings',
		'iam.OIDCProvider',
		'core.Webhook'
	],
	'*.*.except.read': ['core.SystemSettings', 'iam.OIDCProvider', 'core.Webhook']
};

/**
 * The seeded-viewer shape: one wildcard read line whose carve-outs subtract
 * the operator surfaces, plus the `$mine` re-grant on `core.Webhook`.
 */
const VIEWER_MANIFEST = {
	'*.*': ['read'],
	'core.Webhook': ['read'],
	'*.*.except.read': ['core.SystemSettings', 'iam.OIDCProvider', 'core.Webhook']
};

describe('canInManifest', () => {
	it('returns false without a manifest (fail-closed)', () => {
		expect(canInManifest(null, 'crm.Deal', 'read')).toBe(false);
		expect(canInManifest(undefined, 'crm.Deal', 'read')).toBe(false);
	});

	it('returns false for an empty manifest', () => {
		expect(canInManifest({}, 'crm.Deal', 'read')).toBe(false);
	});

	it('short-circuits to true on the admin wildcard *.* → ["*"]', () => {
		const manifest = { '*.*': ['*'] };
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(true);
		expect(canInManifest(manifest, 'core.SystemSettings', 'delete')).toBe(true);
		expect(canInManifest(manifest, 'anything.AtAll', 'promote')).toBe(true);
	});

	it('grants through an exact key', () => {
		const manifest = { 'crm.Deal': ['read', 'promote'] };
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'promote')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'update')).toBe(false);
		expect(canInManifest(manifest, 'crm.Other', 'read')).toBe(false);
	});

	it('grants every action through an exact key holding *', () => {
		const manifest = { 'crm.Deal': ['*'] };
		expect(canInManifest(manifest, 'crm.Deal', 'delete')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'promote')).toBe(true);
	});

	it('grants every doctype in a domain through the domain-wildcard key', () => {
		const manifest = { 'hr.*': ['read'] };
		expect(canInManifest(manifest, 'hr.Request', 'read')).toBe(true);
		expect(canInManifest(manifest, 'hr.Employee', 'read')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(false);
	});

	it('grants every action through a domain-wildcard key holding *', () => {
		const manifest = { 'hr.*': ['*'] };
		expect(canInManifest(manifest, 'hr.Request', 'delete')).toBe(true);
		expect(canInManifest(manifest, 'hr.Request', 'promote')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(false);
	});

	it('grants through the domain-wildcard key when the exact key lacks the action', () => {
		const manifest = { 'hr.*': ['read'], 'hr.Request': ['update'] };
		expect(canInManifest(manifest, 'hr.Request', 'read')).toBe(true);
		expect(canInManifest(manifest, 'hr.Request', 'update')).toBe(true);
	});

	it('does not suppress a domain-wildcard grant with *.*.except carve-outs', () => {
		// The carve-outs belong to the *.* line only — a domain-wide grant
		// stands on its own.
		const manifest = {
			'hr.*': ['read'],
			'*.*': ['read'],
			'*.*.except.read': ['hr.Request']
		};
		expect(canInManifest(manifest, 'hr.Request', 'read')).toBe(true);
	});

	it('consults the domain-wildcard key before the *.* fallback', () => {
		const manifest = { 'hr.*': ['read'], '*.*': ['update'] };
		expect(canInManifest(manifest, 'hr.Request', 'read')).toBe(true);
		expect(canInManifest(manifest, 'hr.Request', 'update')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(false);
	});

	it('falls back to the *.* action list when the exact key is absent', () => {
		const manifest = { '*.*': ['read'] };
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(true);
		expect(canInManifest(manifest, 'core.DocType.Comment', 'read')).toBe(true);
		expect(canInManifest(manifest, 'crm.Deal', 'update')).toBe(false);
	});

	it('falls back when the exact key is present but lacks the action', () => {
		// Editor shape: core.Domain holds update/delete explicitly; the read
		// still resolves through the wildcard line (this fixture keeps
		// core.Domain out of the carve-outs to isolate the fallback).
		const manifest = { '*.*': ['read', 'update'], 'core.Domain': ['update'] };
		expect(canInManifest(manifest, 'core.Domain', 'read')).toBe(true);
		expect(canInManifest(manifest, 'core.Domain', 'update')).toBe(true);
	});

	it('suppresses the fallback for an excepted doctype (exact entry)', () => {
		const manifest = { '*.*': ['read'], '*.*.except.read': ['core.SystemSettings'] };
		expect(canInManifest(manifest, 'core.SystemSettings', 'read')).toBe(false);
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(true);
	});

	it('suppresses the fallback for a prefix-excluded child doctype', () => {
		// An entry on core.DocType also excludes core.DocType.Comment — the
		// same prefix grammar the backend `except` uses.
		const manifest = { '*.*': ['read'], '*.*.except.read': ['core.DocType'] };
		expect(canInManifest(manifest, 'core.DocType', 'read')).toBe(false);
		expect(canInManifest(manifest, 'core.DocType.Comment', 'read')).toBe(false);
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(true);
	});

	it('keeps an explicit key grant even when the doctype is excepted', () => {
		// The carve-outs subtract from the wildcard line only — an explicit
		// re-grant on the same path stands (backend: pure path arithmetic,
		// not a deny system).
		const manifest = {
			'*.*': ['update'],
			'core.DocType': ['update'],
			'*.*.except.update': ['core.DocType']
		};
		expect(canInManifest(manifest, 'core.DocType', 'update')).toBe(true);
		expect(canInManifest(manifest, 'core.DocType', 'read')).toBe(false);
	});

	it('never falls back when the manifest has no wildcard key', () => {
		const manifest = { 'crm.Deal': ['update'] };
		expect(canInManifest(manifest, 'crm.Other', 'update')).toBe(false);
		expect(canInManifest(manifest, 'crm.Deal', 'read')).toBe(false);
	});

	it('grants the editor-role shape per backend carve-outs', () => {
		// core.Webhook: the exact key carries read/update/delete ($mine
		// re-grants); create resolves through the wildcard fallback — its
		// line does not subtract Webhook. The single-union shape denied this
		// create and hid the button (B-85).
		expect(canInManifest(EDITOR_MANIFEST, 'core.Webhook', 'create')).toBe(true);
		expect(canInManifest(EDITOR_MANIFEST, 'core.Webhook', 'update')).toBe(true);
		expect(canInManifest(EDITOR_MANIFEST, 'core.Webhook', 'read')).toBe(true);
		// core.Domain: update/delete ride the exact key; read resolves
		// through the wildcard — its line does not subtract Domain.
		expect(canInManifest(EDITOR_MANIFEST, 'core.Domain', 'update')).toBe(true);
		expect(canInManifest(EDITOR_MANIFEST, 'core.Domain', 'read')).toBe(true);
		// core.SystemSettings: excepted for every action, no exact key.
		expect(canInManifest(EDITOR_MANIFEST, 'core.SystemSettings', 'read')).toBe(false);
		expect(canInManifest(EDITOR_MANIFEST, 'core.SystemSettings', 'create')).toBe(false);
		// Ordinary content doctypes resolve through the fallback.
		expect(canInManifest(EDITOR_MANIFEST, 'crm.Deal', 'read')).toBe(true);
		expect(canInManifest(EDITOR_MANIFEST, 'crm.Deal', 'delete')).toBe(true);
	});

	it('ignores a legacy union-style *.*.except key', () => {
		// The matcher reads only the per-action reserved keys; a leftover
		// union key neither grants nor suppresses.
		const manifest = { '*.*': ['create'], '*.*.except': ['crm.Deal'] };
		expect(canInManifest(manifest, 'crm.Deal', 'create')).toBe(true);
	});

	// The exact checks the command palettes and sidebars place behind their
	// operator surfaces (the Configure palette's platform rows, the live
	// palette's page jumps, the NavPanel Configure row). The seeded roles
	// pin the visible/hidden outcome for every non-custom role.
	describe('palette gate markers (seeded-role shapes)', () => {
		const ADMIN_MANIFEST = { '*.*': ['*'] };

		it('shows the platform rows only where the role holds the gates', () => {
			// Section marker — `can('*.*', 'read')`. Coarse by design: the
			// literal `*.*` key grants without resolving the read carve-outs,
			// so a wildcard-read editor passes it (the sidebar shows the
			// section too, and `/Api/Indexes` + `/Api/Artifacts` are gated on
			// the generic `read *.*` the editor holds).
			expect(canInManifest(ADMIN_MANIFEST, '*.*', 'read')).toBe(true);
			expect(canInManifest(EDITOR_MANIFEST, '*.*', 'read')).toBe(true);
			expect(canInManifest(VIEWER_MANIFEST, '*.*', 'read')).toBe(true);
			// A role without a wildcard line never passes the marker.
			expect(canInManifest({ 'hr.*': ['read'] }, '*.*', 'read')).toBe(false);
		});

		it('keeps System settings admin-only', () => {
			// The item gate — `can('core.SystemSettings', 'read')`. The seed
			// carves the doctype out of the editor/viewer wildcard read, and
			// `/Api/SystemSettings` answers 403 without it.
			expect(canInManifest(ADMIN_MANIFEST, 'core.SystemSettings', 'read')).toBe(true);
			expect(canInManifest(EDITOR_MANIFEST, 'core.SystemSettings', 'read')).toBe(false);
			expect(canInManifest(VIEWER_MANIFEST, 'core.SystemSettings', 'read')).toBe(false);
		});

		it('gates the Configure jump on core.DocType update', () => {
			// The NavPanel Configure row's gate. The editor's `$domain_editor`
			// re-grants aggregate under the exact key; the viewer has no
			// update anywhere.
			expect(canInManifest(ADMIN_MANIFEST, 'core.DocType', 'update')).toBe(true);
			expect(canInManifest(EDITOR_MANIFEST, 'core.DocType', 'update')).toBe(true);
			expect(canInManifest(VIEWER_MANIFEST, 'core.DocType', 'update')).toBe(false);
		});
	});
});

describe('can (store glue)', () => {
	afterEach(() => {
		previewState.active = false;
	});

	it('is a no-op on the server (state stays fail-closed)', () => {
		// SSR safety, mirroring `role.svelte.ts`: the manifest store is
		// browser-only — a server-side write would leak one user's manifest
		// into another user's SSR render. In Node the setter no-ops and every
		// check fails closed.
		setPermissions(EDITOR_MANIFEST);
		expect(getPermissions()).toBeNull();
		expect(can('crm.Deal', 'read')).toBe(false);
	});

	it('returns false with no manifest', () => {
		expect(can('crm.Deal', 'read')).toBe(false);
	});

	it('returns true for every check while a preview session is active', () => {
		previewState.active = true;
		expect(can('crm.Deal', 'read')).toBe(true);
		expect(can('core.SystemSettings', 'delete')).toBe(true);
	});
});

describe('canScopeInManifest', () => {
	it("returns 'denied' without a manifest", () => {
		expect(canScopeInManifest(null, null, 'core.CollectionView', 'create')).toBe('denied');
	});

	it("returns 'unrestricted' on the admin wildcard", () => {
		expect(
			canScopeInManifest(
				{ '*.*': ['*'] },
				{ '*.*': { create: ['mine'] } },
				'core.CollectionView',
				'create'
			)
		).toBe('unrestricted');
	});

	it("returns 'unrestricted' when no scope map is loaded", () => {
		expect(
			canScopeInManifest(
				{ 'core.CollectionView': ['create'] },
				null,
				'core.CollectionView',
				'create'
			)
		).toBe('unrestricted');
	});

	it("returns 'unrestricted' when the scope entry is absent", () => {
		expect(
			canScopeInManifest(
				{ 'core.CollectionView': ['create'] },
				{ 'core.CollectionView': { update: ['mine'] } },
				'core.CollectionView',
				'create'
			)
		).toBe('unrestricted');
	});

	it('returns the alias list of an exact-key grant', () => {
		expect(
			canScopeInManifest(
				{ 'core.CollectionView': ['create'] },
				{ 'core.CollectionView': { create: ['mine'] } },
				'core.CollectionView',
				'create'
			)
		).toEqual(['mine']);
	});

	it('resolves the wildcard-fallback scope from scopes["*.*"]', () => {
		expect(
			canScopeInManifest(
				{ '*.*': ['create'] },
				{ '*.*': { create: ['mine'] } },
				'crm.Deal',
				'create'
			)
		).toEqual(['mine']);
	});

	it('resolves the domain-wildcard scope from scopes["hr.*"]', () => {
		expect(
			canScopeInManifest(
				{ 'hr.*': ['create'] },
				{ 'hr.*': { create: ['mine'] } },
				'hr.Request',
				'create'
			)
		).toEqual(['mine']);
	});

	it("returns 'unrestricted' when the domain-wildcard grant has no scope entry", () => {
		expect(
			canScopeInManifest(
				{ 'hr.*': ['create'] },
				{ 'crm.Deal': { create: ['mine'] } },
				'hr.Request',
				'create'
			)
		).toBe('unrestricted');
	});

	it("returns 'denied' when no exact, domain-wildcard, or *.* key grants", () => {
		expect(
			canScopeInManifest({ 'hr.*': ['read'], '*.*': ['update'] }, {}, 'hr.Request', 'create')
		).toBe('denied');
	});

	it("returns 'unrestricted' when the wildcard fallback has no scope entry", () => {
		expect(
			canScopeInManifest(
				{ '*.*': ['create'] },
				{ 'crm.Deal': { create: ['mine'] } },
				'crm.Deal',
				'create'
			)
		).toBe('unrestricted');
	});

	it("returns 'denied' when the wildcard fallback is suppressed by an except", () => {
		const manifest = { '*.*': ['create'], '*.*.except.create': ['core.SystemSettings'] };
		const scopes = { '*.*': { create: ['mine'] } };
		expect(canScopeInManifest(manifest, scopes, 'core.SystemSettings', 'create')).toBe('denied');
		expect(canScopeInManifest(manifest, scopes, 'crm.Deal', 'create')).toEqual(['mine']);
	});

	it("returns 'denied' when an exact key lacks the action and the doctype is excepted", () => {
		const manifest = {
			'*.*': ['read', 'update'],
			'core.Domain': ['update'],
			'*.*.except.read': ['core.Domain']
		};
		const scopes = { '*.*': { read: [], update: [] } };
		expect(canScopeInManifest(manifest, scopes, 'core.Domain', 'read')).toBe('denied');
		expect(canScopeInManifest(manifest, scopes, 'core.Domain', 'update')).toBe('unrestricted');
	});

	it('resolves the editor webhook create as unrestricted through the fallback (B-85)', () => {
		// The exact $mine key lacks create; the wildcard fallback grants it
		// and reads the scope from scopes["*.*"] (unrestricted — the create
		// line holds no scope).
		const scopes = {
			'*.*': { create: [], update: [], delete: [], read: [] },
			'core.Webhook': { read: ['mine'], update: ['mine'], delete: ['mine'] }
		};
		// An empty alias list reads as unrestricted (the wildcard create line
		// holds no scope).
		expect(canScopeInManifest(EDITOR_MANIFEST, scopes, 'core.Webhook', 'create')).toEqual([]);
		expect(canScopeInManifest(EDITOR_MANIFEST, scopes, 'core.Webhook', 'update')).toEqual(['mine']);
	});
});

describe('canScope (store glue)', () => {
	afterEach(() => {
		previewState.active = false;
	});

	it("returns 'unrestricted' for every check while a preview session is active", () => {
		previewState.active = true;
		expect(canScope('core.CollectionView', 'create')).toBe('unrestricted');
	});

	it('reads the browser-only stores (no-op on the server)', () => {
		// In Node the stores stay null, so the glue fails closed exactly like
		// SSR does; the manifest logic itself is covered by the pure matcher.
		expect(canScope('core.CollectionView', 'create')).toBe('denied');
	});
});

describe('fieldVisibleInTags', () => {
	// Mirrors `RBAC::FieldVisibility.field_visible?`: untagged fields need
	// only the `default` tag, multi-tag fields need every tag, `*` sees all.

	it('keeps an untagged field for a role with the default tag', () => {
		expect(fieldVisibleInTags(undefined, ['default'])).toBe(true);
		expect(fieldVisibleInTags(['default'], ['default'])).toBe(true);
	});

	it('drops a tagged field whose tag is outside the visible set', () => {
		expect(fieldVisibleInTags(['pay'], ['default'])).toBe(false);
	});

	it('needs every tag of a multi-tag field', () => {
		expect(fieldVisibleInTags(['pay', 'pii'], ['default', 'pay'])).toBe(false);
		expect(fieldVisibleInTags(['pay', 'pii'], ['default', 'pay', 'pii'])).toBe(true);
	});

	it('grants everything through the wildcard tag', () => {
		expect(fieldVisibleInTags(['pay'], ['*'])).toBe(true);
	});

	it('treats an empty tag list as untagged', () => {
		expect(fieldVisibleInTags([], ['default'])).toBe(true);
	});

	it('applies no filter when the set is not hydrated', () => {
		expect(fieldVisibleInTags(['pay'], null)).toBe(true);
		expect(fieldVisibleInTags(['pay'], undefined)).toBe(true);
	});
});

describe('fieldVisible (store glue)', () => {
	afterEach(() => {
		previewState.active = false;
	});

	it('is a no-op on the server (no filter without a hydrated store)', () => {
		// SSR safety: the store is browser-only, so Node stays unhydrated and
		// the filter fail-opens — the read mask already omitted hidden data
		// server-side.
		setVisibleTags(['default']);
		expect(getVisibleTagsMap()).toBeNull();
		expect(fieldVisible({ tags: ['pay'] })).toBe(true);
	});

	it('applies no filter without a hydrated store', () => {
		expect(fieldVisible({ tags: ['pay'] })).toBe(true);
	});

	it('grants every check while a preview session is active', () => {
		previewState.active = true;
		expect(fieldVisible({ tags: ['pay'] })).toBe(true);
	});
});
