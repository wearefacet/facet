// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Per-doctype field-tag visibility — the frontend port of the backend
 * `RBAC::VisibleTags` (src/rbac/visible_tags.cr).
 *
 * A role's `visible_tags` is a map keyed by doctype path. Keys use the
 * permission `on` grammar: `*.*` (every doctype), `domain.*` (every doctype
 * in a domain), `domain.Doctype`, or `domain.Doctype.Child`. The effective
 * tag set for a doctype is the union of every entry whose key matches it
 * (prefix-match, like `on`). Entries only add.
 *
 * The admin wildcard is `{"*.*": ["*"]}`. A role with no `visible_tags`
 * reads as `{"*.*": ["default"]}` — fail closed: only untagged fields are
 * visible. The legacy array form (`["default"]`) is accepted on read and
 * normalised to the `*.*` entry.
 *
 * The tag-authority rule (`RBAC::RoleAuthority.tag_errors`) is mirrored by
 * {@link tagUnionOverflowForKey}: a resulting `(key, tag)` is covered when a
 * baseline entry whose key prefix-matches the resulting key carries the tag.
 */

/** The canonical map form of a role's `visible_tags`. */
export type VisibleTagsMap = Record<string, string[]>;

/**
 * The RFC 7386 merge-patch form of a `visible_tags` write. A `null` value
 * removes the stored entry; an omitted key keeps it.
 */
export type VisibleTagsPatch = Record<string, string[] | null>;

/** The wildcard key that matches every doctype. */
export const TAG_WILDCARD_KEY = '*.*';

/** The wildcard tag that sees every field. */
export const TAG_WILDCARD = '*';

/** The tag an untagged field resolves to (implicit `default`). */
export const TAG_DEFAULT = 'default';

/**
 * Normalise a raw `visible_tags` value into the canonical map form.
 *
 * - map (canonical) → keys with string arrays kept; a malformed value
 *   (non-array) is dropped; an empty map reads as the fail-closed default.
 * - array (legacy)  → wrapped as the `*.*` entry.
 * - missing / other → the fail-closed default `{"*.*": ["default"]}`.
 */
export function normalizeVisibleTags(raw: unknown): VisibleTagsMap {
	if (Array.isArray(raw)) {
		return { [TAG_WILDCARD_KEY]: raw.filter((t): t is string => typeof t === 'string') };
	}
	if (raw !== null && typeof raw === 'object' && !Array.isArray(raw)) {
		const out: VisibleTagsMap = {};
		for (const [key, value] of Object.entries(raw as Record<string, unknown>)) {
			if (!Array.isArray(value)) continue;
			const tags = value.filter((t): t is string => typeof t === 'string');
			if (tags.length > 0) out[key] = tags;
		}
		if (Object.keys(out).length === 0) return defaultVisibleTags();
		return out;
	}
	return defaultVisibleTags();
}

/** The fail-closed default: only untagged fields are visible. */
export function defaultVisibleTags(): VisibleTagsMap {
	return { [TAG_WILDCARD_KEY]: [TAG_DEFAULT] };
}

/**
 * True when a `visible_tags` key matches a target doctype path.
 * `*.*` matches everything; `domain.*` matches every doctype in the
 * domain; a concrete key prefix-matches like `on`. Port of
 * `VisibleTags.key_matches?`.
 */
export function tagKeyMatches(key: string, domain: string, path: string[]): boolean {
	const parts = key.split('.');
	if (parts.length < 2) return false;
	const [kdomain, ...kpath] = parts;
	if (kdomain === '*' && kpath.length === 1 && kpath[0] === '*') return true;
	if (kdomain !== '*' && kdomain !== domain) return false;
	if (kpath.length > path.length) return false;
	return kpath.every((k, i) => k === '*' || k === path[i]);
}

/** Splits a `visible_tags` key into its domain + path segments. */
function splitTagKey(key: string): { domain: string; path: string[] } | null {
	const parts = key.split('.');
	if (parts.length < 2) return null;
	return { domain: parts[0], path: parts.slice(1) };
}

/**
 * The union of every entry whose key matches the target doctype path.
 * Port of `VisibleTags#tags_for`.
 */
export function effectiveTagsFor(tags: VisibleTagsMap, domain: string, path: string[]): string[] {
	const out: string[] = [];
	for (const [key, entry] of Object.entries(tags)) {
		if (!tagKeyMatches(key, domain, path)) continue;
		for (const tag of entry) if (!out.includes(tag)) out.push(tag);
	}
	return out;
}

/**
 * The effective tag set for a qualified doctype (`crm.Deal`), or for the
 * wildcard key itself when `qualified` is `*.*`.
 */
export function effectiveTagsForDoctype(tags: VisibleTagsMap, qualified: string): string[] {
	const parts = splitTagKey(qualified);
	if (!parts) return [];
	return effectiveTagsFor(tags, parts.domain, parts.path);
}

/** True when the `*.*` entry carries the wildcard tag — every field, everywhere. */
export function isWildcardVisibility(tags: VisibleTagsMap): boolean {
	return (tags[TAG_WILDCARD_KEY] ?? []).includes(TAG_WILDCARD);
}

/**
 * True when the map carries any concrete (non-`*.*`) entry whose key matches
 * the qualified doctype — the matrix's "has a per-doctype tag entry" test for
 * the Show-granted-only filter.
 */
export function tagEntryExists(tags: VisibleTagsMap, qualified: string): boolean {
	const parts = splitTagKey(qualified);
	if (!parts) return false;
	return Object.keys(tags).some(
		(key) => key !== TAG_WILDCARD_KEY && tagKeyMatches(key, parts.domain, parts.path)
	);
}

/**
 * Per-key set union of several maps — the same fold the backend
 * `TemplateMerge` applies to template `visible_tags`. Keys keep
 * first-seen order; tags keep first-seen order within a key.
 */
export function mergeTagMaps(maps: VisibleTagsMap[]): VisibleTagsMap {
	const out: VisibleTagsMap = {};
	for (const map of maps) {
		for (const [key, tags] of Object.entries(map)) {
			const acc = out[key] ?? (out[key] = []);
			for (const tag of tags) if (!acc.includes(tag)) acc.push(tag);
		}
	}
	return out;
}

/** Deep equality for two maps (key sets and per-key tag sets, order-free). */
export function tagMapsEqual(a: VisibleTagsMap, b: VisibleTagsMap): boolean {
	const ka = Object.keys(a);
	const kb = Object.keys(b);
	if (ka.length !== kb.length) return false;
	for (const key of ka) {
		const ta = a[key];
		const tb = b[key];
		if (!tb || ta.length !== tb.length) return false;
		const set = new Set(tb);
		for (const tag of ta) if (!set.has(tag)) return false;
	}
	return true;
}

/**
 * Build the merge-patch form of a `visible_tags` write.
 *
 * A document update is a JSON merge patch (RFC 7386): a key the patch omits
 * keeps its stored value. Deleting a key from the local map alone therefore
 * never reaches the server — the revocation is a silent no-op. Every working
 * entry goes out as-is, and every committed key the working map no longer
 * carries goes out as an explicit `null` so the server removes it.
 */
export function visibleTagsPatch(
	working: VisibleTagsMap,
	committed: VisibleTagsMap
): VisibleTagsPatch {
	const patch: VisibleTagsPatch = {};
	for (const [key, tags] of Object.entries(working)) patch[key] = [...tags];
	for (const key of Object.keys(committed)) if (!(key in working)) patch[key] = null;
	return patch;
}

/** A sorted, JSON-stable copy of a map (keys sorted, tags sorted). */
export function sortedTagMap(map: VisibleTagsMap): VisibleTagsMap {
	const out: VisibleTagsMap = {};
	for (const key of Object.keys(map).sort()) out[key] = [...map[key]].sort();
	return out;
}

/** True when some baseline entry matching the key carries the tag. The
 * wildcard tag on a matching entry contains everything. */
function baselineEntryCovers(
	map: VisibleTagsMap,
	parts: { domain: string; path: string[] },
	tag: string
): boolean {
	for (const [bkey, btags] of Object.entries(map)) {
		if (!tagKeyMatches(bkey, parts.domain, parts.path)) continue;
		if (btags.includes(tag) || btags.includes(TAG_WILDCARD)) return true;
	}
	return false;
}

/**
 * The tags in `next` for `key` that sit outside the baseline union. The
 * backend rule (`RBAC::RoleAuthority.tag_errors`): a resulting `(key, tag)`
 * is covered when a baseline entry whose key prefix-matches `key` carries
 * the tag; the wildcard tag contains everything.
 *
 * An all-null baseline list (the caller's own tags not yet hydrated)
 * defers the check to the backend, which stays the authority.
 */
export function tagUnionOverflowForKey(
	key: string,
	nextTags: string[],
	baselines: (VisibleTagsMap | null | undefined)[]
): string[] {
	const usable = baselines.filter((b): b is VisibleTagsMap => b !== null && b !== undefined);
	if (usable.length === 0) return [];
	const parts = splitTagKey(key);
	// A malformed key (no `domain.Doctype` shape) can never be covered —
	// mirror the backend's early `return false if parts.size < 2`.
	if (!parts) return [...nextTags];
	return nextTags.filter((tag) => !usable.some((map) => baselineEntryCovers(map, parts, tag)));
}
