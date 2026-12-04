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
		writeAssistantDockWidth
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
		 *  assistant. Configure uses the workspace surface with no `shell`:
		 *  its layout hosts the docked column itself, and this host renders
		 *  the floating window only while undocked. */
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
		 *  it owns its shell and mounts the docked column itself (same store),
		 *  so this host mounts nothing while docked there. */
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

	// The docked column renders inside the workspace AppShell (live routes) or
	// inside the Configure layout's own shell. The host renders the column only
	// for its own AppShell; on Configure it steps aside while docked — the
	// layout mounts the column — and renders the floating window while undocked,
	// so the two never paint two assistants over one page.
	const showDocked = $derived(surface === 'workspace' && docked && !!shell);
	const dockOwnedByRoute = $derived(surface === 'workspace' && docked && !shell);
	const showFloating = $derived(
		surface !== null && getAssistantOpen() && !showDocked && !dockOwnedByRoute
	);
	// The floating window shows the dock toggle on the whole workspace surface:
	// the docked column renders in the host's AppShell (live routes) or in the
	// Configure layout's own shell. The builder surface has no shell to dock
	// into and always floats.
	const dockToggle = $derived(surface === 'workspace' ? toggleAssistantDocked : undefined);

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
				ondocktoggle={toggleAssistantDocked}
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
