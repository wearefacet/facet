<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import RbacDoctypeNode from './RbacDoctypeNode.svelte';
	import RbacDoctypeTree from './RbacDoctypeTree.svelte';
	import type { DoctypeNode, ScopeValue } from './rbacModel.js';
	import type { LineOrigins, TagOrigins } from './roleTemplates.js';
	import type { VisibleTagsMap } from '$lib/iam/roleTags.js';

	let {
		node,
		grants,
		expanded,
		onSet,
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
		/** Set of qualified doctype keys currently expanded in the accordion. */
		expanded: Set<string>;
		/** Replace the scope selection for a (qualified, action) pair. */
		onSet: (qualified: string, action: string, value: ScopeValue[]) => void;
		/** Toggle the accordion open/closed state for a doctype key. */
		onToggleExpand: (qualified: string) => void;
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
		/** Replace a doctype's concrete tag entry. */
		onSetDoctypeTags?: (qualified: string, tags: string[]) => void;
		/** Fired when the user touches a control while the host intercepts
		 * edits (a composed role opens its detach bar). */
		onInterceptEdit?: () => void;
	} = $props();

	const isOpen = $derived(expanded.has(node.qualified));
	const hasChildren = $derived(node.children.length > 0);
</script>

<RbacDoctypeNode
	{node}
	{grants}
	{onSet}
	expandable={hasChildren}
	expanded={isOpen}
	onToggleExpand={() => onToggleExpand(node.qualified)}
	{showOrigins}
	{origins}
	{tagOrigins}
	{visibleTags}
	{tagsEditable}
	{templateLabels}
	{onSetDoctypeTags}
	{onInterceptEdit}
/>

{#if hasChildren && isOpen}
	<div class="node-children" role="group">
		{#each node.children as child (child.qualified)}
			<RbacDoctypeTree
				node={child}
				{grants}
				{expanded}
				{onSet}
				{onToggleExpand}
				{showOrigins}
				{origins}
				{tagOrigins}
				{visibleTags}
				{tagsEditable}
				{templateLabels}
				{onSetDoctypeTags}
				{onInterceptEdit}
			/>
		{/each}
	</div>
{/if}

<style>
	.node-children {
		display: flex;
		flex-direction: column;
	}
</style>
