<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	// The window component binds at module level so the instance script stays
	// focused on state ownership.
	import WorkspaceAssistant from './WorkspaceAssistant.svelte';
</script>

<script lang="ts">
	/**
	 * Stories fixture — mirrors the root layout's shell composition: the page
	 * renders through ONE `AppShell`, either standalone (assistant floating) or
	 * with the assistant as the shell's dock column. The two branches are
	 * mutually exclusive, exactly like `+layout.svelte` — rendering both would
	 * duplicate the whole page inside a second shell, the regression this
	 * guards against.
	 *
	 * Open state comes from the shared assistant store (`assistantOpen.svelte`),
	 * hydrated on mount like the layout. A remount re-hydrates from storage,
	 * which is what the persistence story asserts.
	 */
	import AppShell from '$lib/components/primitives/surfaces/AppShell.svelte';
	import type { AssistantDriver } from '$lib/assistant/index.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { Crumb } from '$lib/components/primitives/surfaces/Topbar.svelte';
	import {
		readAssistantDockWidth,
		writeAssistantDockWidth,
		writeAssistantCollapsed
	} from './assistantWindowState.js';
	import {
		initAssistantOpen,
		getAssistantOpen,
		getAssistantDocked,
		setAssistantOpen,
		toggleAssistantDocked
	} from '$lib/assistantOpen.svelte';

	let {
		/** Workspace-assistant availability (`me.assistant.access`). */
		access = false,
		/** Conversation data source for the dock. */
		driver = undefined,
		/** Data driver for the workspace document surfaces. */
		documentDriver = undefined,
		/** Account id the dock's list filters on. */
		accountId,
		/** Crumb trail shown in the top bar. */
		crumbs = [{ label: 'Dashboard' }] as Crumb[]
	}: {
		access?: boolean;
		driver?: AssistantDriver;
		documentDriver?: DataDriver;
		accountId: string;
		crumbs?: Crumb[];
	} = $props();

	// Hydrate the shared store on mount — the layout's contract. Runs in an
	// effect (post-mount), like the root layout, so it never mutates state
	// during render.
	$effect(() => {
		initAssistantOpen();
	});

	const open = $derived(getAssistantOpen());
	const docked = $derived(getAssistantDocked());

	let dockWidth = $state(readAssistantDockWidth());

	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastDockWidth = dockWidth;
	$effect(() => {
		if (dockWidth !== lastDockWidth) {
			lastDockWidth = dockWidth;
			writeAssistantDockWidth(dockWidth);
		}
	});

	function toggle() {
		setAssistantOpen(!open);
	}

	function toggleDock() {
		toggleAssistantDocked();
		writeAssistantCollapsed(false);
	}

	// The layout's gate: only the workspace surface docks, and only while open.
	const showDocked = $derived(access && open && docked);
	const showFloating = $derived(access && open && !docked);
	const dockColumnWidth = $derived(Math.max(360, Math.min(dockWidth, window.innerWidth - 320)));
</script>

{#if showDocked}
	<!-- Docked branch: the shell itself carries the assistant column. -->
	<AppShell
		{crumbs}
		assistantAvailable={access}
		assistantOpen={open}
		ontoggleassistant={toggle}
		assistantLabel="Assistant"
		dockWidth={dockColumnWidth}
	>
		{#snippet dock()}
			<WorkspaceAssistant
				{accountId}
				{driver}
				{documentDriver}
				docked={true}
				ondocktoggle={toggleDock}
				bind:dockWidth
				onclose={() => setAssistantOpen(false)}
			/>
		{/snippet}
		<div class="page">
			<p>Workspace page</p>
		</div>
	</AppShell>
{:else}
	<!-- Floating branch: the shell renders standalone, the window floats. -->
	<AppShell
		{crumbs}
		assistantAvailable={access}
		assistantOpen={open}
		ontoggleassistant={toggle}
		assistantLabel="Assistant"
	>
		<div class="page">
			<p>Workspace page</p>
		</div>
	</AppShell>
	{#if showFloating}
		<WorkspaceAssistant
			{accountId}
			{driver}
			{documentDriver}
			ondocktoggle={toggleDock}
			onclose={() => setAssistantOpen(false)}
		/>
	{/if}
{/if}

<style>
	.page {
		min-height: 200px;
	}
</style>
