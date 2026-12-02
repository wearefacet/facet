<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	/**
	 * The icon set the chat draws. The shapes come from Lucide (ISC licence,
	 * https://lucide.dev) and are copied in as plain SVG node lists.
	 *
	 * The package must not depend on `@lucide/svelte`: that dependency ships
	 * its icons as raw `.svelte` sources, which only a Svelte-aware bundler can
	 * compile. A host on a plain JavaScript build (no Svelte plugin) would then
	 * fail to resolve them. A local SVG component keeps the published bundle
	 * free of Svelte sources outside this package.
	 */
	type IconName =
		| 'bot'
		| 'x'
		| 'minus'
		| 'maximize'
		| 'minimize'
		| 'send'
		| 'square'
		| 'map-pin'
		| 'message-square-plus'
		| 'panel-left-open'
		| 'panel-left-close'
		| 'archive'
		| 'archive-restore'
		| 'copy'
		| 'check'
		| 'brain'
		| 'chevron-right'
		| 'wrench'
		| 'search'
		| 'loader'
		| 'alert-circle';

	type IconNode = [string, Record<string, string | number>][];

	const PATHS: Record<IconName, IconNode> = {
		bot: [
			['path', { d: 'M12 8V4H8' }],
			['rect', { width: 16, height: 12, x: 4, y: 8, rx: 2 }],
			['path', { d: 'M2 14h2' }],
			['path', { d: 'M20 14h2' }],
			['path', { d: 'M15 13v2' }],
			['path', { d: 'M9 13v2' }]
		],
		x: [
			['path', { d: 'M18 6 6 18' }],
			['path', { d: 'm6 6 12 12' }]
		],
		minus: [['path', { d: 'M5 12h14' }]],
		maximize: [
			['path', { d: 'M15 3h6v6' }],
			['path', { d: 'm21 3-7 7' }],
			['path', { d: 'm3 21 7-7' }],
			['path', { d: 'M9 21H3v-6' }]
		],
		minimize: [
			['path', { d: 'm14 10 7-7' }],
			['path', { d: 'M20 10h-6V4' }],
			['path', { d: 'm3 21 7-7' }],
			['path', { d: 'M4 14h6v6' }]
		],
		send: [
			[
				'path',
				{
					d: 'M14.536 21.686a.5.5 0 0 0 .937-.024l6.5-19a.496.496 0 0 0-.635-.635l-19 6.5a.5.5 0 0 0-.024.937l7.93 3.18a2 2 0 0 1 1.112 1.11z'
				}
			],
			['path', { d: 'm21.854 2.147-10.94 10.939' }]
		],
		square: [['rect', { width: 18, height: 18, x: 3, y: 3, rx: 2 }]],
		'map-pin': [
			[
				'path',
				{
					d: 'M20 10c0 4.993-5.539 10.193-7.399 11.799a1 1 0 0 1-1.202 0C9.539 20.193 4 14.993 4 10a8 8 0 0 1 16 0'
				}
			],
			['circle', { cx: 12, cy: 10, r: 3 }]
		],
		'message-square-plus': [
			[
				'path',
				{
					d: 'M22 17a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 21.286V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2z'
				}
			],
			['path', { d: 'M12 8v6' }],
			['path', { d: 'M9 11h6' }]
		],
		'panel-left-open': [
			['rect', { width: 18, height: 18, x: 3, y: 3, rx: 2 }],
			['path', { d: 'M9 3v18' }],
			['path', { d: 'm14 9 3 3-3 3' }]
		],
		'panel-left-close': [
			['rect', { width: 18, height: 18, x: 3, y: 3, rx: 2 }],
			['path', { d: 'M9 3v18' }],
			['path', { d: 'm16 15-3-3 3-3' }]
		],
		archive: [
			['rect', { width: 20, height: 5, x: 2, y: 3, rx: 1 }],
			['path', { d: 'M4 8v11a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8' }],
			['path', { d: 'M10 12h4' }]
		],
		'archive-restore': [
			['rect', { width: 20, height: 5, x: 2, y: 3, rx: 1 }],
			['path', { d: 'M4 8v11a2 2 0 0 0 2 2h2' }],
			['path', { d: 'M20 8v11a2 2 0 0 1-2 2h-2' }],
			['path', { d: 'm9 15 3-3 3 3' }],
			['path', { d: 'M12 12v9' }]
		],
		copy: [
			['rect', { width: 14, height: 14, x: 8, y: 8, rx: 2, ry: 2 }],
			['path', { d: 'M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2' }]
		],
		check: [['path', { d: 'M20 6 9 17l-5-5' }]],
		brain: [
			['path', { d: 'M12 18V5' }],
			['path', { d: 'M15 13a4.17 4.17 0 01-3-4 4.17 4.17 0 01-3 4' }],
			['path', { d: 'M17.707 6.294A3 3 0 1012 5a3 3 0 10-5.707 1.294' }],
			['path', { d: 'M17.996 5.125a4 4 0 012.526 5.77' }],
			['path', { d: 'M18 18a4 4 0 002-7.465' }],
			['path', { d: 'M19.967 17.482a4 4 0 11-7.967.517 4 4 0 11-7.967-.517' }],
			['path', { d: 'M6 18a4 4 0 01-2-7.465' }],
			['path', { d: 'M6.004 5.125a4 4 0 00-2.526 5.77' }]
		],
		'chevron-right': [['path', { d: 'm9 18 6-6-6-6' }]],
		wrench: [
			[
				'path',
				{
					d: 'M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z'
				}
			]
		],
		search: [
			['path', { d: 'm21 21-4.34-4.34' }],
			['circle', { cx: 11, cy: 11, r: 8 }]
		],
		loader: [
			['path', { d: 'M12 2v4' }],
			['path', { d: 'm16.2 7.8 2.9-2.9' }],
			['path', { d: 'M18 12h4' }],
			['path', { d: 'm16.2 16.2 2.9 2.9' }],
			['path', { d: 'M12 18v4' }],
			['path', { d: 'm4.9 19.1 2.9-2.9' }],
			['path', { d: 'M2 12h4' }],
			['path', { d: 'm4.9 4.9 2.9 2.9' }]
		],
		'alert-circle': [
			['circle', { cx: 12, cy: 12, r: 10 }],
			['line', { x1: 12, x2: 12, y1: 8, y2: 12 }],
			['line', { x1: 12, x2: 12.01, y1: 16, y2: 16 }]
		]
	};
</script>

<script lang="ts">
	let {
		name,
		size = 24,
		strokeWidth = 2,
		fill = 'none'
	}: {
		/** Which icon to draw. */
		name: IconName;
		/** Rendered width and height in pixels. */
		size?: number;
		/** Stroke width in user units. */
		strokeWidth?: number;
		/** SVG fill — `currentColor` for solid shapes such as the stop button. */
		fill?: string;
	} = $props();
</script>

<svg
	xmlns="http://www.w3.org/2000/svg"
	width={size}
	height={size}
	viewBox="0 0 24 24"
	{fill}
	stroke="currentColor"
	stroke-width={strokeWidth}
	stroke-linecap="round"
	stroke-linejoin="round"
	aria-hidden="true"
	class="lucide-icon"
>
	{#each PATHS[name] as [tag, attrs]}
		<svelte:element this={tag} {...attrs} />
	{/each}
</svg>
