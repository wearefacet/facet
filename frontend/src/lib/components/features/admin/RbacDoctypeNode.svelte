<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import RbacScopeSelect from './RbacScopeSelect.svelte';
	import RbacTagChips from './RbacTagChips.svelte';
	import HoverHint from '../../primitives/content/HoverHint.svelte';
	import { ChevronDown, ChevronRight } from '@lucide/svelte';
	import { humanize } from '$lib/doctype/types.js';
	import type { DoctypeNode, ScopeValue } from './rbacModel.js';
	import type { LineOrigins, TagOrigins } from './roleTemplates.js';
	import type { VisibleTagsMap } from '$lib/iam/roleTags.js';
	import { TAG_WILDCARD, effectiveTagsForDoctype, tagKeyMatches } from '$lib/iam/roleTags.js';
	import * as m from '$lib/paraglide/messages';
	import {
		descendantCount,
		actionsFor,
		actionDescription,
		CORE_ACTIONS,
		ALL_SCOPE,
		scopeOptionsFor
	} from './rbacModel.js';
	import { UNRESTRICTED } from './roleTemplates.js';

	let {
		node,
		grants,
		onSet,
		expandable = false,
		expanded = false,
		onToggleExpand,
		showOrigins = false,
		origins = null,
		tagOrigins = null,
		visibleTags,
		tagsEditable = true,
		templateLabels = null,
		onSetDoctypeTags,
		onInterceptEdit
	}: {
		node: DoctypeNode;
		grants: Record<string, Partial<Record<string, ScopeValue[]>>>;
		/** Replace the scope selection for a (qualified, action) pair. */
		onSet: (qualified: string, action: string, value: ScopeValue[]) => void;
		/** Whether this node has children (so the accordion caret is rendered). */
		expandable?: boolean;
		/** Accordion open state for this node (only meaningful when expandable). */
		expanded?: boolean;
		/** Toggle the accordion state for this node. */
		onToggleExpand?: () => void;
		/** Show the composed-role origin dots + tooltips. */
		showOrigins?: boolean;
		/** Per-line origin map from `mergeTemplates` (composed mode only). */
		origins?: LineOrigins | null;
		/** Per-tag origin map from `mergeTemplates` (composed mode only). */
		tagOrigins?: TagOrigins | null;
		/** The role's (or template's) full `visible_tags` map. */
		visibleTags: VisibleTagsMap;
		/** Whether per-doctype tag entries are editable (custom roles + templates). */
		tagsEditable?: boolean;
		/** Template name → display label, for the origin tooltips. */
		templateLabels?: Record<string, string> | null;
		/** Replace this doctype's concrete tag entry. */
		onSetDoctypeTags?: (qualified: string, tags: string[]) => void;
		/** Fired when the user touches a control while the host intercepts
		 * edits (a composed role opens its detach bar). */
		onInterceptEdit?: () => void;
	} = $props();

	const depthPx = $derived(node.depth * 18);
	const numDescendants = $derived(descendantCount(node));

	// Actions rendered as pickers in this row: the four canonical CRUD
	// actions followed by any custom (named) actions declared on the doctype,
	// alphabetically. Custom actions become real permissions in the wire
	// format (e.g. `{action: 'move_stage', on: 'crm.Deal'}`).
	const actions = $derived(actionsFor(node.def));

	// Custom-scope options declared on this doctype. Empty for doctypes
	// without a `scopes:` block — the picker's "Custom scopes" group is
	// omitted entirely in that case.
	const customScopes = $derived(scopeOptionsFor(node.def));

	// Per-action current scope selection. Falls back to an empty array
	// ("None") when no row exists for this doctype yet, or when the action
	// hasn't been set.
	function scopeOf(action: string): ScopeValue[] {
		return grants[node.qualified]?.[action] ?? [];
	}

	// "Active" = at least one action grants access. Drives the row's accent
	// background + the doctype name color, so touched doctypes stand out at
	// a glance when scrolling through hundreds of rows.
	const rowState = $derived(grants[node.qualified]);
	const activeActions = $derived(
		rowState ? actions.filter((a) => (rowState[a]?.length ?? 0) > 0) : []
	);
	const isActive = $derived(activeActions.length > 0);
	// Per-action status: 'none' | 'all' | 'custom'. Used to color each
	// picker's wrapper so the user sees the access type without opening it.
	function statusOf(action: string): 'none' | 'all' | 'custom' {
		const v = scopeOf(action);
		if (v.length === 0) return 'none';
		if (v.length === 1 && v[0] === ALL_SCOPE) return 'all';
		return 'custom';
	}

	// ── Origin dots (composed mode) ───────────────────────────────────────
	// The per-cell origin explanation: which template granted each scope of
	// the current selection. Read through the merge's origin map; a cell the
	// merge did not produce (an action no template grants) reads as "no
	// template grants this".

	function label(name: string): string {
		return templateLabels?.[name] ?? name;
	}

	function scopeLabel(scope: string): string {
		if (scope === ALL_SCOPE) return m.audit_filter_all_option();
		const opt = customScopes.find((o) => o.value === scope);
		return opt ? opt.label.replace(/^\\\$/, '$') : scope;
	}

	/** The dots for a cell: the union of contributing templates over the
	 * selection's scopes, in first-seen order. */
	function cellDots(action: string): string[] {
		if (!showOrigins) return [];
		const perAction = origins?.[node.qualified]?.[action];
		if (!perAction) return [];
		const out: string[] = [];
		for (const scope of scopeOf(action)) {
			const key = scope === ALL_SCOPE ? UNRESTRICTED : scope;
			for (const name of perAction[key] ?? []) {
				if (!out.includes(name)) out.push(name);
			}
		}
		return out;
	}

	/** The cell's tooltip: which template contributed which scope. */
	function cellTitle(action: string): string {
		if (!showOrigins) return '';
		const perAction = origins?.[node.qualified]?.[action];
		const selection = scopeOf(action);
		if (!perAction || selection.length === 0) return m.rbac_origin_none();
		const parts: string[] = [];
		const allNames = perAction[UNRESTRICTED] ?? [];
		if (selection.includes(ALL_SCOPE) && allNames.length > 0) {
			parts.push(m.rbac_origin_all_from({ names: allNames.map(label).join(' · ') }));
		}
		for (const scope of selection) {
			if (scope === ALL_SCOPE) continue;
			const names = perAction[scope] ?? [];
			if (names.length === 0) continue;
			parts.push(
				m.rbac_origin_scope_from({ scope: scopeLabel(scope), names: names.map(label).join(' · ') })
			);
		}
		return parts.length > 0 ? parts.join(' · ') : m.rbac_origin_none();
	}

	// ── Per-doctype field tags ────────────────────────────────────────────
	// The row's chips show the *effective* tag set (every matching entry's
	// union, like the backend read mask); the expandable editor edits this
	// doctype's *concrete* entry only (`visible_tags[qualified]`).

	const effectiveTags = $derived(effectiveTagsForDoctype(visibleTags, node.qualified));

	// Effective per-tag origins: merged across every matching entry's key
	// (`*.*` + `crm.*` + `crm.Deal` all contribute).
	const effectiveTagOrigins = $derived.by<Record<string, string[]> | null>(() => {
		if (!showOrigins || !tagOrigins) return null;
		const out: Record<string, string[]> = {};
		for (const [key, perTag] of Object.entries(tagOrigins)) {
			if (!tagKeyMatches(key, node.domain, node.path)) continue;
			for (const [tag, names] of Object.entries(perTag)) {
				const acc = out[tag] ?? (out[tag] = []);
				for (const name of names) if (!acc.includes(name)) acc.push(name);
			}
		}
		return out;
	});

	/** The fields a tag unlocks on this doctype: tagged fields that are not
	 * visible under the current effective set (without the tag itself). */
	function fieldsUnlockedBy(tag: string): string {
		if (effectiveTags.includes(TAG_WILDCARD)) {
			return m.rbac_tag_unlocks_everything();
		}
		const eff = new Set(effectiveTags.filter((t) => t !== tag));
		const unlocked: string[] = [];
		for (const [fname, field] of Object.entries(node.def.fields ?? {})) {
			const ftags = field.tags && field.tags.length > 0 ? field.tags : ['default'];
			if (!ftags.includes(tag)) continue;
			if (ftags.every((t) => eff.has(t))) continue;
			unlocked.push(field.title?.trim() || humanize(fname));
		}
		if (unlocked.length === 0) return m.rbac_tag_unlocks_nothing({ tag });
		return m.rbac_tag_unlocks({ fields: unlocked.slice(0, 8).join(', ') });
	}

	// The concrete entry being edited (absent = no tags yet on this key).
	const concreteTags = $derived(visibleTags[node.qualified] ?? []);
	const hasConcreteEntry = $derived(node.qualified in visibleTags);
	let tagsOpen = $state(false);

	function setDoctypeTags(next: string[]) {
		onSetDoctypeTags?.(node.qualified, next);
	}
</script>

<div
	role="treeitem"
	aria-selected="false"
	aria-expanded={expandable ? expanded : undefined}
	class="node-row"
	class:node-active={isActive}
	class:node-root={node.depth === 0}
	style="--node-depth: {node.depth}; padding-left: {depthPx + 12}px"
>
	<div class="node-head">
		<button
			type="button"
			class="node-caret"
			class:caret-open={expanded}
			class:caret-hidden={!expandable}
			onclick={() => expandable && onToggleExpand?.()}
			aria-expanded={expandable ? expanded : undefined}
			aria-label={expanded ? m.admin_collapse_button() : m.admin_expand_button()}
			title={expanded ? m.admin_collapse_subtree_title() : m.admin_expand_subtree_title()}
			disabled={!expandable}
		></button>
		<span class="node-name" title={node.def.doctype}>{node.doctype}</span>
		{#if node.def.description}
			<HoverHint
				text={node.def.description}
				label={m.admin_doctype_hint_aria({ name: node.qualified })}
			/>
		{/if}
		<div class="node-spacer"></div>
		{#if isActive}
			<span
				class="node-active-badge"
				title={m.admin_active_badge_title({ count: activeActions.length })}
			>
				{m.admin_active_badge({ count: activeActions.length })}
			</span>
		{/if}
		{#if numDescendants > 0}
			<button
				type="button"
				class="node-cascade"
				class:caret-open={expanded}
				onclick={() => onToggleExpand?.()}
				aria-expanded={expanded}
				title={m.admin_cascade_title({ count: numDescendants })}
			>
				{expanded
					? m.admin_cascade_collapse({ count: numDescendants })
					: m.admin_cascade_expand({ count: numDescendants })}
			</button>
		{/if}
	</div>
	<div class="node-actions">
		{#each actions as action (action)}
			<div class="node-action" data-status={statusOf(action)}>
				<span
					class="node-action-label"
					class:node-action-custom={!CORE_ACTIONS.includes(action as (typeof CORE_ACTIONS)[number])}
				>
					{humanize(action)}
					<!-- Renders nothing without a description — CRUD labels stay bare. -->
					<HoverHint
						text={actionDescription(node.def, action)}
						label={m.admin_action_hint_aria({ action: humanize(action) })}
					/>
				</span>
				<RbacScopeSelect
					options={customScopes}
					selected={scopeOf(action)}
					onchange={(v) => onSet(node.qualified, action, v)}
					intercept={onInterceptEdit}
					dots={showOrigins ? cellDots(action) : null}
					cellTitle={cellTitle(action)}
				/>
			</div>
		{/each}
	</div>

	<!-- Per-doctype field visibility. -->
	<div class="node-tags">
		<span class="node-tags-label">{m.rbac_visible_fields_label()}</span>
		<RbacTagChips
			tags={effectiveTags}
			originMap={effectiveTagOrigins}
			{showOrigins}
			tooltipFor={fieldsUnlockedBy}
			{onInterceptEdit}
		/>
		<div class="node-tags-spacer"></div>
		{#if tagsEditable && onSetDoctypeTags}
			<button
				type="button"
				class="node-tags-toggle"
				aria-expanded={tagsOpen}
				onclick={() => (tagsOpen = !tagsOpen)}
			>
				{#if tagsOpen}<ChevronDown size={12} strokeWidth={2} aria-hidden="true" />
				{:else}<ChevronRight size={12} strokeWidth={2} aria-hidden="true" />{/if}
				{hasConcreteEntry ? m.rbac_tag_edit_this_doctype() : m.rbac_tag_add_this_doctype()}
			</button>
		{/if}
	</div>
	{#if tagsOpen && tagsEditable && onSetDoctypeTags}
		<div class="node-tags-editor">
			<span class="node-tags-key">{node.qualified}</span>
			<RbacTagChips
				tags={concreteTags}
				editable
				onchange={setDoctypeTags}
				inputLabel={m.rbac_tag_add_for_aria({ doctype: node.qualified })}
			/>
		</div>
	{/if}
</div>

<style>
	/* Alternating depth tint: even depths use surface, odd depths use
	   surface-2. Root rows get a slightly stronger surface-3 to visually
	   delimit aggregate roots across the tree. */
	.node-row {
		border-bottom: 1px solid var(--border);
		padding: 8px 12px 10px;
		display: flex;
		flex-direction: column;
		gap: 8px;
		background: var(--surface);
	}
	.node-row:last-child {
		border-bottom: none;
	}

	/* Zebra striping for non-root rows by depth parity. */
	.node-row:not(.node-root) {
		background: var(--surface-2);
	}

	/* Active row: tint the whole wrapper so touched doctypes are visible
	   at a glance when scrolling through hundreds of rows. */
	.node-row.node-active {
		background: color-mix(in srgb, var(--accent-weak) 60%, var(--surface));
	}
	.node-row.node-active:not(.node-root) {
		background: color-mix(in srgb, var(--accent-weak) 50%, var(--surface-2));
	}

	/* Stronger visual delimiter for aggregate roots (depth 0). */
	.node-row.node-root {
		border-top: 2px solid var(--border-strong);
	}
	.node-row.node-root:first-child {
		border-top: none;
	}

	.node-head {
		display: flex;
		align-items: center;
		gap: 8px;
		min-height: 24px;
	}

	.node-caret {
		width: 16px;
		height: 16px;
		flex-shrink: 0;
		background: none;
		border: none;
		padding: 0;
		cursor: pointer;
		color: var(--text-2);
		font-size: 9px;
		line-height: 1;
		display: inline-flex;
		align-items: center;
		justify-content: center;
		border-radius: var(--r-sm);
	}
	.node-caret::before {
		content: '▶';
		display: block;
		transition: transform 0.12s;
	}
	.node-caret.caret-open::before {
		transform: rotate(90deg);
	}
	.node-caret.caret-hidden {
		visibility: hidden;
	}
	.node-caret:disabled {
		cursor: default;
	}

	.node-name {
		font-size: 13px;
		font-weight: 600;
		color: var(--text);
		white-space: nowrap;
	}
	.node-active .node-name {
		color: var(--accent-ink);
	}

	.node-spacer {
		flex: 1 1 auto;
	}

	.node-active-badge {
		font-family: var(--font-mono);
		font-size: 10px;
		font-weight: 700;
		letter-spacing: 0.04em;
		text-transform: uppercase;
		color: var(--accent-ink);
		background: var(--accent-weak);
		border: 1px solid color-mix(in srgb, var(--accent-ink) 30%, transparent);
		padding: 1px 6px;
		border-radius: var(--r-pill);
		white-space: nowrap;
	}

	.node-cascade {
		font-family: var(--font-sans);
		font-size: 11px;
		font-weight: 500;
		color: var(--accent-ink);
		background: var(--accent-weak);
		border: 1px solid color-mix(in srgb, var(--accent-ink) 30%, transparent);
		padding: 3px 8px;
		border-radius: var(--r-sm);
		white-space: nowrap;
		cursor: pointer;
		transition:
			background 0.12s,
			border-color 0.12s;
	}
	.node-cascade:hover {
		background: color-mix(in srgb, var(--accent-weak) 80%, var(--surface));
		border-color: color-mix(in srgb, var(--accent-ink) 50%, transparent);
	}

	/* Grid: fixed 4-column layout. The canonical CRUD four fit on row one;
	   any custom (named) actions declared on the doctype wrap onto
	   subsequent rows of 4 — so a 3-custom-action doctype renders as
	   a 4-wide first row plus a 1-wide second row, instead of crushing
	   7 pickers into one row. */
	.node-actions {
		display: grid;
		grid-template-columns: repeat(4, minmax(0, 1fr));
		gap: 8px 12px;
	}

	.node-action {
		display: flex;
		flex-direction: column;
		gap: 4px;
		min-width: 0;
	}
	.node-action-label {
		display: inline-flex;
		align-items: center;
		gap: 3px;
		font-size: 11px;
		font-weight: 600;
		letter-spacing: 0.04em;
		text-transform: uppercase;
		color: var(--text-3);
	}
	/* Color the label + Select trigger by picker status. */
	.node-action[data-status='all'] .node-action-label {
		color: var(--accent-ink);
	}
	.node-action[data-status='custom'] .node-action-label {
		color: var(--accent-ink);
	}
	/* `none` stays neutral gray via the global rule above. */

	/* Let the Select fill its grid cell, including the trigger button. */
	.node-action :global(.select-wrap) {
		width: 100%;
	}
	.node-action :global(.select-field-wrap) {
		width: 100%;
		padding: 6px 26px 6px 9px;
		font-size: 12px;
		border: 1px solid var(--border);
		background: var(--surface);
		transition:
			background 0.12s,
			border-color 0.12s;
	}
	/* Status-tint the trigger itself so the access type is legible at a
	   glance without opening the dropdown. */
	.node-action[data-status='all'] :global(.scope-select-trigger) {
		background: color-mix(in srgb, var(--accent-weak) 70%, var(--surface));
		border-color: color-mix(in srgb, var(--accent-ink) 30%, var(--border));
	}
	.node-action[data-status='custom'] :global(.scope-select-trigger) {
		background: color-mix(in srgb, var(--accent-weak) 90%, var(--surface));
		border-color: color-mix(in srgb, var(--accent-ink) 45%, var(--border));
		font-weight: 600;
	}
	.node-action :global(.scope-select-dropdown) {
		min-width: 200px;
		max-width: 320px;
	}

	/* ── Per-doctype visible-fields row ─────────────────────────────────── */
	.node-tags {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 8px;
		margin-top: 2px;
		font-size: 13px;
		color: var(--text-2);
	}
	.node-tags-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
		white-space: nowrap;
	}
	.node-tags-spacer {
		flex: 1 1 auto;
	}
	.node-tags-toggle {
		display: inline-flex;
		align-items: center;
		gap: 3px;
		border: 1px solid var(--border);
		background: var(--surface);
		color: var(--text-2);
		border-radius: var(--r-sm);
		padding: 3px 8px;
		font-size: 11.5px;
		cursor: pointer;
		white-space: nowrap;
	}
	.node-tags-toggle:hover {
		background: var(--surface-2);
		color: var(--text);
	}
	.node-tags-editor {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 10px;
		padding: 8px 10px;
		border: 1px dashed var(--border);
		border-radius: var(--r);
		background: color-mix(in srgb, var(--surface-2) 60%, var(--surface));
	}
	.node-tags-key {
		font-family: var(--font-mono);
		font-size: 11.5px;
		color: var(--text-3);
	}

	@media (max-width: 720px) {
		.node-actions {
			grid-template-columns: repeat(2, minmax(0, 1fr));
		}
	}
</style>
