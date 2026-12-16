<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import HoverHint from '../../primitives/content/HoverHint.svelte';
	import RbacDoctypeTree from './RbacDoctypeTree.svelte';
	import RbacTagChips from './RbacTagChips.svelte';
	import {
		filterTree,
		deriveExpandedKeys,
		descendantCount,
		grantPasses,
		type DoctypeNode,
		type DomainTree,
		type EditorState,
		type ScopeValue,
		type LineOrigins,
		type TagOrigins
	} from './rbacModel.js';
	import {
		TAG_WILDCARD_KEY,
		effectiveTagsForDoctype,
		tagEntryExists,
		type VisibleTagsMap
	} from '$lib/iam/roleTags.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * The grants matrix — the shared per-doctype permission surface used by
	 * the roles editor (RbacEditor) and the template editor
	 * (TemplateEditor). Owns the search box, the Expand/Collapse and
	 * Show-granted-only toolbar, the domain accordion, the `*.*` baseline
	 * tag row, and the per-doctype "Visible fields" tag rows. The host owns
	 * the state being rendered and every write callback, so the same matrix
	 * serves a composed role's origin dots (intercepted editing) and a
	 * custom role's free editing.
	 */

	let {
		tree,
		grants,
		origins = null,
		tagOrigins = null,
		visibleTags,
		/** Whether the tag editors (baseline + per-doctype) are active. When
		 * false the baseline editor renders read-only and the per-doctype
		 * editors are intercepted (a composed role opens the detach bar). */
		tagsEditable = true,
		/** Show the origin dots + tooltips (composed mode). */
		showOrigins = false,
		templateLabels = null,
		onSet,
		onSetBaselineTags,
		onSetDoctypeTags,
		onInterceptEdit,
		resetKey
	}: {
		tree: DomainTree[];
		/** The per-doctype grants being rendered. Named `grants`, not `state`:
		 * a binding named `state` shadows the `$state` rune in Svelte 5. */
		grants: EditorState;
		/** Per-line origin map from `mergeTemplates` (composed mode only). */
		origins?: LineOrigins | null;
		tagOrigins?: TagOrigins | null;
		visibleTags: VisibleTagsMap;
		tagsEditable?: boolean;
		showOrigins?: boolean;
		/** Template name → display label, for the origin tooltips. */
		templateLabels?: Record<string, string> | null;
		/** Replace the scope selection for a (qualified, action) pair. */
		onSet: (qualified: string, action: string, value: ScopeValue[]) => void;
		/** Replace the `*.*` baseline entry's tags. */
		onSetBaselineTags: (tags: string[]) => void;
		/** Replace a doctype's concrete tag entry. An empty array removes the
		 * entry from the host's working map; the host's save sends an explicit
		 * `null` for it (the write is an RFC 7386 merge patch). */
		onSetDoctypeTags: (qualified: string, tags: string[]) => void;
		/** Fired when the user touches a control while the host is
		 * intercepting edits (a composed role opens its detach bar). */
		onInterceptEdit?: () => void;
		/** When this key changes (e.g. the host switched role or template),
		 * the accordion forgets the user's manual toggles and re-derives its
		 * defaults from the new state's footprint. */
		resetKey?: string;
	} = $props();

	// ── Search ─────────────────────────────────────────────────────────────
	let search = $state('');
	const filteredTree = $derived(filterTree(tree, search));

	// ── Show granted only ──────────────────────────────────────────────────
	// Second filter pass on top of the search: keep only the doctype rows
	// that carry a grant (or a concrete tag entry). Ancestors of surviving
	// rows stay as scaffolding, the same inclusion rule filterTree applies.
	let grantedOnly = $state(false);
	const shownTree = $derived(grantedOnly ? grantPass(filteredTree) : filteredTree);

	function grantPass(domains: DomainTree[]): DomainTree[] {
		const out: DomainTree[] = [];
		for (const domain of domains) {
			const roots: DoctypeNode[] = [];
			for (const root of domain.roots) {
				const filtered = grantFilterNode(root);
				if (filtered) roots.push(filtered);
			}
			if (roots.length > 0) out.push({ ...domain, roots });
		}
		return out;
	}

	function grantFilterNode(node: DoctypeNode): DoctypeNode | undefined {
		const row = grants[node.qualified];
		const selfGranted = grantPasses(node, row) || tagEntryExists(visibleTags, node.qualified);
		const children: DoctypeNode[] = [];
		for (const child of node.children) {
			const filtered = grantFilterNode(child);
			if (filtered) children.push(filtered);
		}
		if (!selfGranted && children.length === 0) return undefined;
		return { ...node, children };
	}

	// ── Accordion state ─────────────────────────────────────────────────────
	const DOMAIN_KEY_PREFIX = 'domain:';
	function domainKey(name: string): string {
		return `${DOMAIN_KEY_PREFIX}${name}`;
	}

	const defaultExpanded = $derived(deriveExpandedKeys(tree, grants));
	let expanded = $state<Set<string>>(new Set());
	let userToggled = $state(false);

	// A host-driven content switch (role/template change) restores the
	// auto-expand behaviour.
	$effect(() => {
		void resetKey;
		userToggled = false;
	});

	// Reset to defaults whenever the rendered state's footprint changes —
	// but only until the user manually toggles something (then leave them
	// alone). Reading `defaultExpanded` (a $derived) inside the effect keeps
	// the reset reactive to role/template switches in the host.
	$effect(() => {
		void defaultExpanded;
		if (!userToggled) {
			const next = new Set(defaultExpanded);
			for (const k of defaultExpanded) {
				const segs = k.split('.');
				if (segs.length >= 2) next.add(domainKey(segs[0]));
			}
			expanded = next;
		}
	});

	function toggleExpand(qualified: string) {
		userToggled = true;
		const next = new Set(expanded);
		if (next.has(qualified)) next.delete(qualified);
		else next.add(qualified);
		expanded = next;
	}

	function toggleDomain(name: string) {
		toggleExpand(domainKey(name));
	}

	function isDomainExpanded(name: string): boolean {
		return expanded.has(domainKey(name));
	}

	function addSubtreeKeys(node: DoctypeNode, acc: Set<string>) {
		acc.add(node.qualified);
		for (const child of node.children) addSubtreeKeys(child, acc);
	}

	function expandAll() {
		userToggled = true;
		const next = new Set(expanded);
		for (const domain of shownTree) {
			next.add(domainKey(domain.domain));
			for (const root of domain.roots) addSubtreeKeys(root, next);
		}
		expanded = next;
	}

	function collapseAll() {
		userToggled = true;
		expanded = new Set();
	}

	// ── Domain counts ──────────────────────────────────────────────────────
	function countDoctypes(roots: DoctypeNode[]): number {
		let n = 0;
		for (const root of roots) n += 1 + descendantCount(root);
		return n;
	}

	function countTouched(roots: DoctypeNode[]): number {
		let n = 0;
		function walk(node: DoctypeNode) {
			const v = grants[node.qualified];
			if (v) {
				const any = Object.entries(v).some(([, val]) => Array.isArray(val) && val.length > 0);
				if (any) n += 1;
			}
			for (const child of node.children) walk(child);
		}
		for (const root of roots) walk(root);
		return n;
	}

	// ── Baseline tag row ───────────────────────────────────────────────────
	// The `*.*` entry every doctype adds to. Editable for custom roles and
	// templates; read-only with origin dots for a composed role (the chips
	// fire onInterceptEdit there).
	const baselineTags = $derived(visibleTags[TAG_WILDCARD_KEY] ?? []);
	const baselineOrigins = $derived(tagOrigins?.[TAG_WILDCARD_KEY] ?? null);
	const baselineEffective = $derived(effectiveTagsForDoctype(visibleTags, TAG_WILDCARD_KEY));
</script>

{#if tree.length === 0}
	<p class="rbac-empty">{m.admin_no_doctypes()}</p>
{:else}
	<div class="rbac-toolbar">
		<div class="rbac-search">
			<input
				type="search"
				class="rbac-search-input"
				placeholder={m.admin_search_placeholder()}
				bind:value={search}
				aria-label={m.admin_search_aria()}
			/>
			{#if search}
				<button
					type="button"
					class="rbac-search-clear"
					aria-label={m.admin_search_clear_aria()}
					onclick={() => (search = '')}>×</button
				>
			{/if}
		</div>
		<div class="rbac-toolbar-actions">
			<button
				type="button"
				class="rbac-tool-btn rbac-tool-toggle"
				class:rbac-tool-on={grantedOnly}
				aria-pressed={grantedOnly}
				onclick={() => (grantedOnly = !grantedOnly)}>{m.admin_show_granted_only()}</button
			>
			<button type="button" class="rbac-tool-btn" onclick={expandAll}>{m.admin_expand_all()}</button
			>
			<button type="button" class="rbac-tool-btn" onclick={collapseAll}
				>{m.admin_collapse_all()}</button
			>
		</div>
	</div>

	{#if filteredTree.length === 0}
		<p class="rbac-empty">{m.admin_no_match({ query: search })}</p>
	{:else if shownTree.length === 0}
		<p class="rbac-empty">{m.admin_show_granted_empty()}</p>
	{:else}
		<!-- Baseline tag row — the `*.*` entry every doctype adds to. -->
		<div class="rbac-baseline">
			<span class="rbac-baseline-label">{m.rbac_visible_fields_label()}</span>
			<span class="rbac-baseline-scope">{m.rbac_visible_fields_all()}</span>
			{#if tagsEditable}
				<RbacTagChips
					tags={baselineTags}
					editable
					onchange={onSetBaselineTags}
					inputLabel={m.rbac_tag_add_baseline_aria()}
				/>
			{:else}
				<RbacTagChips
					tags={baselineEffective}
					originMap={baselineOrigins}
					{showOrigins}
					{onInterceptEdit}
				/>
			{/if}
			<span class="rbac-baseline-hint">{m.rbac_visible_fields_hint()}</span>
		</div>

		<div class="rbac-domains" role="tree" aria-label={m.admin_tree_aria()}>
			{#each shownTree as domain (domain.domain)}
				<section
					role="treeitem"
					aria-selected="false"
					aria-expanded={isDomainExpanded(domain.domain)}
					class="rbac-domain"
					class:rbac-domain-collapsed={!isDomainExpanded(domain.domain)}
					style="--domain-color: {domain.color ?? 'var(--text-3)'}"
				>
					<header class="rbac-domain-head">
						<button
							type="button"
							class="rbac-domain-caret"
							class:caret-open={isDomainExpanded(domain.domain)}
							onclick={() => toggleDomain(domain.domain)}
							aria-expanded={isDomainExpanded(domain.domain)}
							aria-label={isDomainExpanded(domain.domain)
								? m.admin_collapse_domain_aria()
								: m.admin_expand_domain_aria()}
						></button>
						<span class="rbac-domain-pill">{domain.domain}</span>
						{#if domain.description}
							<HoverHint
								text={domain.description}
								label={m.admin_domain_hint_aria({ name: domain.domain })}
							/>
						{/if}
						<span class="rbac-domain-spacer"></span>
						<span
							class="rbac-domain-count"
							class:rbac-domain-count-active={countTouched(domain.roots) > 0}
							title={m.admin_doctypes_count_title({
								touched: countTouched(domain.roots),
								total: countDoctypes(domain.roots)
							})}
						>
							<span class="rbac-domain-count-active">{countTouched(domain.roots)}</span>
							<span class="rbac-domain-count-sep">/</span>
							<span class="rbac-domain-count-total">{countDoctypes(domain.roots)}</span>
						</span>
						<button
							type="button"
							class="rbac-domain-toggle"
							onclick={() => toggleDomain(domain.domain)}
						>
							{isDomainExpanded(domain.domain)
								? m.admin_collapse_button()
								: m.admin_expand_button()}
						</button>
					</header>

					{#if isDomainExpanded(domain.domain)}
						<div class="rbac-domain-tree" role="group">
							{#each domain.roots as root (root.qualified)}
								<RbacDoctypeTree
									node={root}
									{grants}
									{expanded}
									{showOrigins}
									{origins}
									{tagOrigins}
									{visibleTags}
									{tagsEditable}
									{templateLabels}
									{onSet}
									onToggleExpand={toggleExpand}
									{onSetDoctypeTags}
									{onInterceptEdit}
								/>
							{/each}
						</div>
					{/if}
				</section>
			{/each}
		</div>
	{/if}
{/if}

<style>
	.rbac-empty {
		font-size: 13px;
		color: var(--text-3);
		padding: 12px 0;
	}
	.rbac-toolbar {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 10px;
		margin-bottom: 14px;
	}
	.rbac-search {
		position: relative;
		flex: 1 1 260px;
		max-width: 520px;
	}
	.rbac-search-input {
		width: 100%;
		box-sizing: border-box;
		padding: 8px 30px 8px 12px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-size: 13px;
	}
	.rbac-search-input::placeholder {
		color: var(--text-3);
	}
	.rbac-search-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}
	.rbac-search-clear {
		position: absolute;
		right: 6px;
		top: 50%;
		transform: translateY(-50%);
		border: none;
		background: none;
		color: var(--text-3);
		cursor: pointer;
		font-size: 15px;
		padding: 2px 6px;
		line-height: 1;
	}
	.rbac-search-clear:hover {
		color: var(--text);
	}
	.rbac-toolbar-actions {
		display: flex;
		flex-wrap: wrap;
		gap: 6px;
	}
	.rbac-tool-btn {
		border: 1px solid var(--border);
		background: var(--surface);
		color: var(--text-2);
		border-radius: var(--r);
		padding: 7px 12px;
		font-size: 12px;
		cursor: pointer;
	}
	.rbac-tool-btn:hover {
		background: var(--surface-2);
		color: var(--text);
	}
	.rbac-tool-toggle.rbac-tool-on {
		border-color: var(--accent);
		background: var(--accent-weak);
		color: var(--accent-ink);
		font-weight: 600;
	}

	.rbac-baseline {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 10px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		padding: 10px 16px;
		margin-bottom: 14px;
	}
	.rbac-baseline-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text);
		white-space: nowrap;
	}
	.rbac-baseline-scope {
		font-size: 12px;
		color: var(--text-3);
		white-space: nowrap;
	}
	.rbac-baseline-hint {
		font-size: 12px;
		color: var(--text-3);
		margin-left: auto;
	}

	.rbac-domains {
		display: flex;
		flex-direction: column;
		gap: 12px;
	}
	.rbac-domain {
		background: var(--surface);
		border: 1px solid var(--border);
		border-left: 3px solid var(--domain-color, var(--text-3));
		border-radius: var(--r-lg);
		overflow: hidden;
	}
	.rbac-domain-collapsed .rbac-domain-head {
		border-bottom: none;
	}
	.rbac-domain-head {
		display: flex;
		align-items: center;
		gap: 10px;
		padding: 10px 16px;
		background: var(--surface-2);
		border-bottom: 1px solid var(--border);
	}
	.rbac-domain-caret {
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
	}
	.rbac-domain-caret::before {
		content: '▶';
		display: block;
		transition: transform 0.12s;
	}
	.rbac-domain-caret.caret-open::before {
		transform: rotate(90deg);
	}
	.rbac-domain-spacer {
		flex: 1 1 auto;
	}
	.rbac-domain-count {
		font-family: var(--font-mono);
		font-size: 12px;
		border: 1px solid var(--border);
		border-radius: var(--r-pill);
		padding: 2px 10px;
		color: var(--text-3);
		background: var(--surface);
	}
	.rbac-domain-count-active {
		color: var(--accent-ink);
		font-weight: 700;
	}
	.rbac-domain-count-sep {
		padding: 0 2px;
	}
	.rbac-domain-toggle {
		border: 1px solid var(--border);
		background: var(--surface);
		color: var(--text-2);
		border-radius: var(--r);
		padding: 4px 10px;
		font-size: 11.5px;
		cursor: pointer;
	}
	.rbac-domain-toggle:hover {
		background: var(--surface-2);
		color: var(--text);
	}
	.rbac-domain-pill {
		font-family: var(--font-mono);
		font-weight: 700;
		font-size: 12px;
		letter-spacing: 0.04em;
		text-transform: uppercase;
		color: var(--domain-color, var(--text-2));
	}
	.rbac-domain-tree {
		display: flex;
		flex-direction: column;
	}
</style>
