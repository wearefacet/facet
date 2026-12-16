<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	// Data-only layout: the load redirects legacy tab URLs to the role page
	// (see +layout.ts). No chrome — the role page owns it.
	let { children }: { children: import('svelte').Snippet } = $props();
</script>

{@render children?.()}
