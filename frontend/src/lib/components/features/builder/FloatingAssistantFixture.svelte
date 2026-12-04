<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	// The window component binds at module level so the instance script stays
	// focused on state ownership.
	import FloatingAssistant from './FloatingAssistant.svelte';
</script>

<script lang="ts">
	/**
	 * Stories fixture — mirrors the root layout's builder branch: the page
	 * renders through ONE `AppShell` (builder mode), either standalone (the
	 * assistant floating) or with the assistant as the shell's dock column.
	 * The two branches are mutually exclusive, exactly like `+layout.svelte` —
	 * rendering both would duplicate the whole page inside a second shell,
	 * the regression this guards against.
	 *
	 * Open state comes from the shared assistant store (`assistantOpen.svelte`),
	 * hydrated on mount like the layout. A remount re-hydrates from storage,
	 * which is what a persistence story asserts.
	 */
	import AppShell from '$lib/components/primitives/surfaces/AppShell.svelte';
	import type { AssistantDriver } from '$lib/assistant/index.js';
	import { readAssistantDockWidth, writeAssistantDockWidth } from '../chat/assistantWindowState.js';
	import {
		initAssistantOpen,
		getAssistantOpen,
		getAssistantDocked,
		setAssistantOpen,
		toggleAssistantDocked
	} from '$lib/assistantOpen.svelte';

	let {
		/** Conversation data source for the assistant. */
		driver = undefined,
		/** Draft domain id the assistant is scoped to. */
		draftDomain
	}: {
		driver?: AssistantDriver;
		draftDomain: string;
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
	}

	// The layout's gate: the builder surface docks while open — the column
	// mounts in this shell (the host steps aside, exactly like on Configure).
	const showDocked = $derived(open && docked);
	const showFloating = $derived(open && !docked);
	const dockColumnWidth = $derived(Math.max(360, Math.min(dockWidth, window.innerWidth - 320)));
</script>

{#snippet dockColumn()}
	<FloatingAssistant
		{draftDomain}
		{driver}
		docked={true}
		ondocktoggle={toggleDock}
		bind:dockWidth
		onclose={() => setAssistantOpen(false)}
	/>
{/snippet}

{#if showDocked}
	<!-- Docked branch: the shell itself carries the assistant column. -->
	<AppShell
		builderMode
		assistantOpen={open}
		ontoggleassistant={toggle}
		dock={dockColumn}
		dockWidth={dockColumnWidth}
	>
		<div class="page">
			<p>Builder page</p>
		</div>
	</AppShell>
{:else}
	<!-- Floating branch: the shell renders standalone, the window floats over
		it — mounted outside the shell, exactly like `AssistantHost` does. -->
	<AppShell builderMode assistantOpen={open} ontoggleassistant={toggle}>
		<div class="page">
			<p>Builder page</p>
		</div>
	</AppShell>
	{#if showFloating}
		<FloatingAssistant
			{draftDomain}
			{driver}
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
