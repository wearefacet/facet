<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	// The configure landing redirects to the first section the active role may
	// open (see `$lib/configure/sections.ts`). The shell load computes that
	// route and refuses the shell outright when no section is available, so
	// `configureLanding` is always a real destination here. Keeping the route
	// explicit (rather than relying on SvelteKit's index fallthrough) so a
	// future landing page can replace the redirect without disturbing the
	// section subtrees.
	import { goto } from '$app/navigation';
	import { onMount } from 'svelte';
	import * as m from '$lib/paraglide/messages';
	import type { LayoutData } from './$types';

	let { data }: { data: LayoutData } = $props();

	onMount(() => {
		goto(data.configureLanding, { replaceState: true });
	});
</script>

<svelte:head>
	<title>{m.configure_page_title()}</title>
</svelte:head>
