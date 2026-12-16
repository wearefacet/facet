// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Pure helpers for role templates — the frontend port of the backend
// `RBAC::TemplateMerge` (src/rbac/template_merge.cr) plus the impact
// arithmetic the editor and the picker drawer need.
//
// `mergeTemplates` is specced against the shared fixture set in
// `spec/fixtures/rbac/template_merge/` — the same fixtures the backend
// merge spec runs (rbacModel.spec.ts reads them directly). See
// `doc/backend/rbac.md` → Merge.

import { TAG_WILDCARD_KEY, mergeTagMaps, type VisibleTagsMap } from '$lib/iam/roleTags.js';
import type { PermissionRaw } from './rbacModel.js';

/** The slice of an `iam.RoleTemplate` document the merge reads. */
export interface TemplateContentLike {
	permissions?: unknown[];
	visible_tags?: VisibleTagsMap;
}

/**
 * Per-line origin tracking: which template contributed each scope value.
 *
 * Keyed `path → action → scope → template names` (refs order). The scope
 * key {@link UNRESTRICTED} marks the unrestricted contribution (a template
 * line with no scope / `$all`). A folded line's scope union and its
 * origins grow together, so the editor can render per-cell origin dots
 * and tooltips.
 */
export type LineOrigins = Record<string, Record<string, Record<string, string[]>>>;

/** Per-tag origin tracking: which template contributed each tag, per key. */
export type TagOrigins = Record<string, Record<string, string[]>>;

/** The scope key under which an unrestricted line's contribution lands. */
export const UNRESTRICTED = '';

/**
 * The origin-dot palette — one colour per template, assigned by name hash
 * so a template keeps the same dot across every surface (chips, matrix
 * cells, tag chips) without a stored colour. Values are the example mock's
 * gold-system-adjacent hues (see the role-templates plan, §8).
 */
export const TEMPLATE_DOT_COLORS = [
	'#5840c7', // violet
	'#145f76', // teal
	'#8f4720', // rust
	'#2f6b3a', // green
	'#7c3a5f', // plum
	'#5a6473', // slate
	'#8c6410', // gold
	'#3d6b52' // jade
] as const;

/** The stable dot colour for a template name. */
export function templateDotColor(name: string): string {
	let hash = 0;
	for (let i = 0; i < name.length; i++) hash = (hash * 31 + name.charCodeAt(i)) >>> 0;
	return TEMPLATE_DOT_COLORS[hash % TEMPLATE_DOT_COLORS.length];
}

/** The merged rights of a set of templates, plus their origins. */
export interface MergedTemplates {
	/** Folded permission lines, in template order. */
	permissions: PermissionRaw[];
	/** Per-key tag union. An empty union reads as the fail-closed default. */
	visible_tags: VisibleTagsMap;
	lineOrigins: LineOrigins;
	tagOrigins: TagOrigins;
}

/** The fold-group separator — NUL cannot appear inside any wire field. */
const SEP = String.fromCharCode(0);

/**
 * The role write the delete resolution's remove branch sends for one
 * referencing role (`doc/backend/rbac.md` → Deletion):
 *
 * - Refs that remain go out as the `template_refs` write — the compose
 *   path re-merges the role's rights from them, and the role stays
 *   composed on the templates it still follows.
 * - No ref remains: the empty merge goes out as an explicit rights write
 *   (`permissions: []`, `visible_tags` at the fail-closed default) — the
 *   role becomes custom with no rights and keeps detach provenance.
 *
 * A bare `{template_refs: []}` write never carries the remove intent —
 * the server reads it as detach and keeps the materialized rights.
 */
export type TemplateRemovalWrite =
	| { template_refs: string[] }
	| { permissions: PermissionRaw[]; visible_tags: VisibleTagsMap };

/** Builds the remove-resolution write for one role from its current refs. */
export function templateRemovalWrite(
	currentRefs: string[],
	removedName: string
): TemplateRemovalWrite {
	const remaining = currentRefs.filter((ref) => ref !== removedName);
	if (remaining.length > 0) return { template_refs: remaining };
	const emptyMerge = mergeTemplates([], []);
	return { permissions: emptyMerge.permissions, visible_tags: emptyMerge.visible_tags };
}

/**
 * Port of the backend `RBAC::TemplateMerge.merge` — the pure merge of role
 * templates into a composed role's materialized rights — plus origin
 * tracking for the editor's origin dots.
 *
 * - **permissions** — concatenate the lines in `refs` order, then fold:
 *   lines with the same `action` / `on` / sorted `except` share one line
 *   whose scope is the union of the group's scopes (enforcement ORs every
 *   matching line). An unrestricted member collapses the group to
 *   unrestricted. First-seen order is preserved.
 * - **visible_tags** — per-key set union; an empty union reads as the
 *   fail-closed default.
 * - **origins** — for each folded line, which template contributed each
 *   scope value (and for each tag key, which template contributed each
 *   tag). Drives the composed-role origin dots and tooltips.
 *
 * Malformed permission lines (missing `action` / `on`) are skipped — the
 * same defensive posture the backend merge takes.
 */
export function mergeTemplates(
	templates: (TemplateContentLike | undefined | null)[],
	refs: string[]
): MergedTemplates {
	const lines: { perm: PermissionRaw; ref: string }[] = [];
	const tagMaps: VisibleTagsMap[] = [];
	const tagOrigins: TagOrigins = {};

	templates.forEach((template, index) => {
		const ref = refs[index] ?? `#${index}`;
		if (!template) return;
		for (const raw of template.permissions ?? []) {
			const perm = asPermissionRaw(raw);
			if (perm) lines.push({ perm, ref });
		}
		const tags = template.visible_tags ?? {};
		tagMaps.push(tags);
		for (const [key, tagList] of Object.entries(tags)) {
			const perTag = (tagOrigins[key] ??= {});
			for (const tag of tagList) {
				const names = (perTag[tag] ??= []);
				if (!names.includes(ref)) names.push(ref);
			}
		}
	});

	// Fold by (action, on, sorted except); scopes union, `$all` collapses.
	const groups = new Map<
		string,
		{ perm: PermissionRaw; scopes: string[]; unrestricted: boolean; origins: Map<string, string[]> }
	>();
	const order: string[] = [];
	for (const { perm, ref } of lines) {
		const key = lineGroupKey(perm);
		const entry = groups.get(key);
		const scopesOfLine = perm.scope && perm.scope.length > 0 ? perm.scope : [];
		const originKeys = scopesOfLine.length > 0 ? scopesOfLine : [UNRESTRICTED];
		if (entry) {
			for (const s of scopesOfLine) if (!entry.scopes.includes(s)) entry.scopes.push(s);
			if (scopesOfLine.length === 0) entry.unrestricted = true;
			for (const s of originKeys) {
				const names = entry.origins.get(s) ?? (entry.origins.set(s, []), entry.origins.get(s)!);
				if (!names.includes(ref)) names.push(ref);
			}
		} else {
			const origins = new Map<string, string[]>();
			for (const s of originKeys) origins.set(s, [ref]);
			groups.set(key, {
				perm,
				scopes: [...scopesOfLine],
				unrestricted: scopesOfLine.length === 0,
				origins
			});
			order.push(key);
		}
	}

	const permissions: PermissionRaw[] = [];
	const lineOrigins: LineOrigins = {};
	for (const key of order) {
		const entry = groups.get(key)!;
		const out: PermissionRaw = { action: entry.perm.action, on: entry.perm.on };
		const effectiveScope = entry.unrestricted ? [] : [...entry.scopes].sort();
		if (effectiveScope.length > 0) out.scope = effectiveScope;
		if (entry.perm.except && entry.perm.except.length > 0)
			out.except = [...entry.perm.except].sort();
		permissions.push(out);

		const perAction = (lineOrigins[out.on] ??= {});
		const originMap: Record<string, string[]> = {};
		for (const [scope, names] of entry.origins) originMap[scope] = [...names];
		perAction[out.action] = originMap;
	}

	const visible_tags = mergeTagMaps(tagMaps);
	if (Object.keys(visible_tags).length === 0) {
		visible_tags[TAG_WILDCARD_KEY] = ['default'];
	} else {
		// The backend wire form sorts each key's tags
		// (`TemplateMerge::Merged#visible_tags_json`) — mirror it so a saved
		// composed role matches byte-for-byte what the server writes.
		for (const key of Object.keys(visible_tags)) {
			visible_tags[key] = [...visible_tags[key]].sort();
		}
	}

	return { permissions, visible_tags, lineOrigins, tagOrigins };
}

/** The fold key: action, `on`, and the sorted `except` list. */
function lineGroupKey(p: PermissionRaw): string {
	const except = [...(p.except ?? [])].sort().join(',');
	return [p.action, p.on, except].join(SEP);
}

/** Coerce a raw permission line, skipping malformed entries. */
function asPermissionRaw(raw: unknown): PermissionRaw | null {
	if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return null;
	const rec = raw as Record<string, unknown>;
	if (typeof rec.action !== 'string' || rec.action.length === 0) return null;
	if (typeof rec.on !== 'string' || rec.on.length === 0) return null;
	const out: PermissionRaw = { action: rec.action, on: rec.on };
	// The legacy single-string scope form normalises to a one-element array;
	// any `$all` entry collapses the whole line to unrestricted (absent key).
	const scope = Array.isArray(rec.scope)
		? rec.scope.filter((s): s is string => typeof s === 'string')
		: typeof rec.scope === 'string'
			? [rec.scope]
			: [];
	if (scope.includes('$all')) {
		// The explicit unrestricted sentinel collapses — absent key.
	} else if (scope.length > 0) {
		out.scope = scope;
	}
	if (Array.isArray(rec.except)) {
		const except = rec.except.filter((e): e is string => typeof e === 'string');
		if (except.length > 0) out.except = except;
	}
	return out;
}

/** The line's scope as the canonical alias array (`$all` collapses). */
export function effectiveScopeOf(p: PermissionRaw): string[] {
	const scope = p.scope ?? [];
	return scope.includes('$all') ? [] : scope;
}

/** One-line human rendering of a permission line, for diff lists
 * (impact dialog, compare dialog, picker drawer). Scopes sort, mirroring
 * the backend fold, so a line renders the same wherever it appears. */
export function formatPermissionLine(p: PermissionRaw): string {
	const scope = [...effectiveScopeOf(p)].sort();
	const scopeText = scope.length === 0 ? 'All' : scope.join(' · ');
	const exceptText = p.except && p.except.length > 0 ? ` except ${p.except.join(', ')}` : '';
	return `${p.action} ${p.on} — ${scopeText}${exceptText}`;
}

/**
 * Conservative implication arithmetic — the TS port of
 * `RBAC::Permission#implied_by?`: every authorization `line` grants is also
 * granted by `holder`. Unsupported or uncertain shapes return `false`.
 */
export function impliedBy(line: PermissionRaw, holder: PermissionRaw): boolean {
	if (holder.action !== '*' && holder.action !== line.action) return false;
	if (!reachContainedBy(line.on, holder.on)) return false;
	if (!holderExceptContained(line, holder)) return false;

	const lineScope = effectiveScopeOf(line);
	const holderScope = effectiveScopeOf(holder);
	// An unrestricted holder implies any scope; an unrestricted line is
	// implied only by an unrestricted holder.
	if (holderScope.length === 0) return true;
	if (lineScope.length === 0) return false;
	return lineScope.every((s) => holderScope.includes(s));
}

/** True when `line`'s `on` reach is contained by `holder`'s (prefix rule). */
function reachContainedBy(on: string, holderOn: string): boolean {
	const [lineDomain, ...linePath] = on.split('.');
	const [holderDomain, ...holderPath] = holderOn.split('.');
	if (lineDomain === '*') return holderDomain === '*';
	if (holderDomain === '*') return true;
	if (holderDomain !== lineDomain) return false;
	if (holderPath.length > linePath.length) return false;
	return holderPath.every((seg, i) => seg === linePath[i]);
}

/** True when every holder `except` entry intersecting `line`'s reach is
 * also excluded there. */
function holderExceptContained(line: PermissionRaw, holder: PermissionRaw): boolean {
	return (holder.except ?? []).every((entry) => {
		if (!exceptIntersectsReach(entry, line.on)) return true;
		return (line.except ?? []).includes(entry);
	});
}

/** True when a concrete carve-out path overlaps an `on` reach (both
 * prefix directions; the wildcard reach touches every entry). */
function exceptIntersectsReach(entry: string, on: string): boolean {
	const [entryDomain, ...entryPath] = entry.split('.');
	const [lineDomain, ...linePath] = on.split('.');
	if (lineDomain === '*') return true;
	if (entryDomain !== lineDomain) return false;
	const [smaller, larger] =
		entryPath.length <= linePath.length ? [entryPath, linePath] : [linePath, entryPath];
	return smaller.every((seg, i) => seg === larger[i]);
}

/** The fold key used by {@link diffPermissionLines} — the backend impact
 * line key: action, `on`, sorted scope, sorted except. */
function lineKey(p: PermissionRaw): string {
	return [
		p.action,
		p.on,
		[...effectiveScopeOf(p)].sort().join(','),
		[...(p.except ?? [])].sort().join(',')
	].join(SEP);
}

/**
 * Diff two merged permission arrays: lines added, lines removed, and how
 * many proposed lines widen the current grant (a proposed line not implied
 * by any current line — the backend impact rule). Scope-sorting in the key
 * keeps a re-ordered OR list from reading as a change.
 */
export function diffPermissionLines(
	current: PermissionRaw[],
	proposed: PermissionRaw[]
): { added: PermissionRaw[]; removed: PermissionRaw[]; widened: number } {
	const currentKeys = new Set(current.map(lineKey));
	const proposedKeys = new Set(proposed.map(lineKey));
	const added = proposed.filter((p) => !currentKeys.has(lineKey(p)));
	const removed = current.filter((p) => !proposedKeys.has(lineKey(p)));
	const widened = proposed.filter((p) => !current.some((c) => impliedBy(p, c))).length;
	return { added, removed, widened };
}
