<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	// The configure landing redirects to the first section the active role may
	// open (see `$lib/configure/sections.ts`). The shell load computes that
	// route and refuses the shell outright when no section is available, so
	// the landing is always a real destination here. Keeping the route
	// explicit (rather than relying on SvelteKit's index fallthrough) so a
	// future landing page can replace the redirect without disturbing the
	// section subtrees.
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { onMount } from 'svelte';
	import * as m from '$lib/paraglide/messages';
	import { landingRoute } from '$lib/configure/sections.js';

	onMount(() => {
		goto(resolve(landingPath()), { replaceState: true });
	});

	/**
	 * The landing path, typed as the app's literal routes so `resolve()`
	 * accepts it (the navigation rule refuses a bare path string).
	 * `landingRoute()` reads the same section table the shell load used.
	 */
	function landingPath():
		| '/Configure/domains'
		| '/Configure/apps'
		| '/Configure/access/roles'
		| '/Configure/currencies'
		| '/Configure/packages'
		| '/Configure/audit'
		| '/Configure/platform/settings'
		| '/' {
		return landingRoute() ?? '/';
	}
</script>

<svelte:head>
	<title>{m.configure_page_title()}</title>
</svelte:head>
