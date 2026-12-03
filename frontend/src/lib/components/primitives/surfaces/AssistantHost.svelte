<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import FloatingAssistant from '$lib/components/features/builder/FloatingAssistant.svelte';
	import WorkspaceAssistant from '$lib/components/features/chat/WorkspaceAssistant.svelte';
	import AppShell from './AppShell.svelte';
	import type { Crumb } from './Topbar.svelte';
	import type { NavDomain } from '$lib/navTypes';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { IdentityProps } from './IdentityProps.js';
	import {
		getAssistantOpen,
		getAssistantDocked,
		setAssistantOpen,
		toggleAssistantDocked
	} from '$lib/assistantOpen.svelte';
	import {
		readAssistantDockWidth,
		writeAssistantDockWidth,
		writeAssistantCollapsed
	} from '$lib/components/features/chat/assistantWindowState.js';

	let {
		surface,
		draftDomain,
		accountId,
		name = m.assistant_title(),
		assistantConfigured = true,
		/** The AppShell props for the workspace surface. The docked assistant
		 * owns the shell's third column, so the host renders the shell itself
		 * when docked. */
		shell = undefined,
		children
	}: {
		/** Which assistant mount the current route gets. `null` mounts
		 *  nothing — the consent page and unauthenticated routes render no
		 *  assistant. Configure uses the workspace surface with no `shell`, so
		 *  its assistant always floats. */
		surface: 'builder' | 'workspace' | null;
		/** Draft domain id for the builder surface. */
		draftDomain: string;
		/** Account id for the workspace surface. */
		accountId: string;
		/** The configured assistant name both surfaces render. */
		name?: string;
		/** Whether an AI provider is configured for the installation (an API
		 *  key resolves). `false` keeps the dock visible but disables
		 *  conversation creation with an explanatory message. */
		assistantConfigured?: boolean;
		/** AppShell composition for the docked workspace. Required for the
		 *  docked presentation: the shell renders the assistant column, so it
		 *  must be built here instead of by the caller. Configure passes none —
		 *  it owns its shell, so the docked presentation never mounts there and
		 *  the window falls back to floating. */
		shell?: {
			crumbs: Crumb[];
			domains: NavDomain[];
			activeDomainId: string;
			activeDoctype: string | undefined;
			collapsed: boolean;
			ontoggle: (collapsed: boolean) => void;
			assistantAvailable: boolean;
			assistantLabel: string;
			driver?: DataDriver;
			showSearch: boolean;
			onsearch: () => void;
			ontoggleassistant: () => void;
		} & IdentityProps;
		/** The page content the shell wraps (docked presentation only). */
		children?: import('svelte').Snippet;
	} = $props();

	// Docked presentation lives in the shared assistant store, not a local read:
	// the root layout gates the standalone shell on the SAME reactive value, so
	// both agree on the first client render and never render two shells.
	const docked = $derived(getAssistantDocked());

	// Docked-column width — persisted so the size the user set survives.
	let dockWidth = $state(readAssistantDockWidth());
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastDockWidth = dockWidth;
	$effect(() => {
		if (dockWidth !== lastDockWidth) {
			lastDockWidth = dockWidth;
			writeAssistantDockWidth(dockWidth);
		}
	});

	function toggleDock() {
		toggleAssistantDocked();
		// A floating window restored from a collapsed bar would reopen as a bare
		// title bar; the dock toggle always returns a full window.
		writeAssistantCollapsed(false);
	}

	// The docked column renders inside the workspace AppShell, so it needs the
	// shell composition. Configure owns its shell and passes none: there the
	// docked state degrades to the floating window, and the host never wraps
	// the page in a second shell.
	const showDocked = $derived(surface === 'workspace' && docked && !!shell);
	const showFloating = $derived(surface !== null && getAssistantOpen() && !showDocked);
	// The floating window shows the dock toggle only where docking can apply —
	// a shell exists to host the column. Without one (Configure) the button
	// would toggle a state no surface renders, a silent no-op.
	const dockToggle = $derived(shell ? toggleDock : undefined);

	// Live viewport cap so a width saved on a wide screen never crowds a
	// narrow one. Reserves room for the rail and a usable main column.
	const RESERVED_SHELL_WIDTH = 320;
	const dockColumnWidth = $derived(
		typeof window === 'undefined'
			? dockWidth
			: Math.max(320, Math.min(dockWidth, window.innerWidth - RESERVED_SHELL_WIDTH))
	);
</script>

<!-- Docked workspace assistant: the shell renders it as a third column
     between the rail and the main content. -->
{#if showDocked && getAssistantOpen()}
	<AppShell {...shell} assistantOpen={true} dockWidth={dockColumnWidth}>
		{#snippet dock()}
			<WorkspaceAssistant
				{accountId}
				{name}
				configured={assistantConfigured}
				docked={true}
				ondocktoggle={toggleDock}
				bind:dockWidth
				onclose={() => setAssistantOpen(false)}
			/>
		{/snippet}
		{@render children?.()}
	</AppShell>
{:else if showFloating}
	{#if surface === 'builder'}
		<!-- FloatingAssistant is position:fixed, so it floats over the AppShell
			regardless of the grid layout. Rendered outside AppShell so the
			AppShell's grid no longer needs the 3rd assistant column. -->
		<FloatingAssistant
			{draftDomain}
			{name}
			configured={assistantConfigured}
			onclose={() => setAssistantOpen(false)}
		/>
	{:else if surface === 'workspace'}
		<!-- WorkspaceAssistant floats over the live application when not docked. -->
		<WorkspaceAssistant
			{accountId}
			{name}
			configured={assistantConfigured}
			ondocktoggle={dockToggle}
			onclose={() => setAssistantOpen(false)}
		/>
	{/if}
{/if}
