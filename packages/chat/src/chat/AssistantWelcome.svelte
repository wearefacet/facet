<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { getMessagesContext } from '../message-context.js';
	import type { Snippet } from 'svelte';

	const messageContext = getMessagesContext();
	const m = $derived(messageContext.current);

	/**
	 * AssistantWelcome — the empty state of the assistant chat: an
	 * illustration, a one-line pitch, a short list of example prompts, and
	 * an optional recent-conversations section.
	 *
	 * `ChatPanel` renders it when no conversation is selected and the
	 * installation has an AI provider. The copy is surface-specific: the host
	 * passes its own `subtitle` and `examples`.
	 *
	 * When `onpick` is set, each example is a button that hands its text to
	 * the composer; without it the examples render as plain text.
	 *
	 * The optional `recent` snippet renders under the examples — the
	 * surface's last conversations, one click away (see
	 * `WelcomeRecentChats.svelte`).
	 *
	 * The illustration uses the design tokens only, so it re-themes with the
	 * window surface.
	 */

	let {
		subtitle,
		examples,
		onpick = undefined,
		recent = undefined
	}: {
		/** One-line description of what this surface's assistant can do. */
		subtitle: string;
		/** Example prompts shown under the "For example" label. */
		examples: string[];
		/** Called with an example's text when the user picks it. */
		onpick?: (text: string) => void;
		/** Optional recent-conversations section, rendered under the examples. */
		recent?: Snippet;
	} = $props();
</script>

<div class="welcome">
	<svg class="art" viewBox="0 0 260 150" role="img" aria-label={m.assistant_welcome_art_aria()}>
		<circle class="halo" cx="130" cy="84" r="70" />
		<path class="tent" d="M78 104 L94 66 L130 50 L166 66 L182 104 Z" />
		<path
			class="tent-lines"
			d="M94 66 L110 104 M130 50 L130 104 M166 66 L150 104 M94 66 L130 76 L166 66"
		/>
		<path class="base" d="M70 110 H190 L180 122 H80 Z" />

		<g class="card">
			<rect class="card-bg" x="14" y="44" width="58" height="40" rx="6" />
			<path class="card-lines" d="M24 56 H54 M24 64 H62 M24 72 H46" />
			<path class="wire" d="M72 64 Q84 64 90 72" />
		</g>

		<g class="card">
			<rect class="card-bg" x="188" y="30" width="58" height="40" rx="6" />
			<rect class="bar" x="198" y="40" width="12" height="20" rx="2" />
			<rect class="bar" x="214" y="46" width="12" height="14" rx="2" />
			<rect class="bar-accent" x="230" y="36" width="8" height="24" rx="2" />
			<path class="wire" d="M188 56 Q176 58 170 68" />
		</g>

		<g class="bubble">
			<path
				class="bubble-bg"
				d="M150 8 H204 a6 6 0 0 1 6 6 V30 a6 6 0 0 1 -6 6 H168 L158 44 V36 H150 a6 6 0 0 1 -6 -6 V14 a6 6 0 0 1 6 -6 Z"
			/>
			<circle class="dot" cx="164" cy="22" r="2.4" />
			<circle class="dot" cx="177" cy="22" r="2.4" />
			<circle class="dot" cx="190" cy="22" r="2.4" />
		</g>

		<path class="spark" d="M44 22 l3 7 7 3 -7 3 -3 7 -3 -7 -7 -3 7 -3 Z" />
		<path class="spark spark-2" d="M226 104 l2 5 5 2 -5 2 -2 5 -2 -5 -5 -2 5 -2 Z" />
	</svg>

	<div class="pitch">
		<h2>{m.assistant_welcome_title()}</h2>
		<p>{subtitle}</p>
	</div>

	<div class="examples">
		<span class="examples-label">{m.assistant_welcome_examples_label()}</span>
		<ul>
			{#each examples as example (example)}
				<li>
					{#if onpick}
						<button type="button" onclick={() => onpick(example)}>{example}</button>
					{:else}
						<span>{example}</span>
					{/if}
				</li>
			{/each}
		</ul>
	</div>

	{#if recent}
		{@render recent()}
	{/if}
</div>

<style>
	.welcome {
		flex: 1;
		display: flex;
		flex-direction: column;
		align-items: center;
		justify-content: center;
		gap: 26px;
		padding: 32px 24px;
		text-align: center;
	}

	.art {
		display: block;
		width: min(260px, 72%);
		height: auto;
	}

	/* Design tokens only — the art re-themes with the window surface. */
	.halo {
		fill: color-mix(in srgb, var(--facet-accent) 6%, transparent);
	}
	.tent {
		fill: color-mix(in srgb, var(--facet-accent) 10%, transparent);
		stroke: var(--facet-accent);
		stroke-width: 1.8;
		stroke-linejoin: round;
	}
	.tent-lines {
		fill: none;
		stroke: var(--facet-accent);
		stroke-width: 1.2;
		opacity: 0.6;
	}
	.base {
		fill: var(--facet-accent);
	}
	.card-bg {
		fill: var(--facet-surface);
		stroke: var(--facet-border-strong);
		stroke-width: 1.25;
	}
	.card-lines {
		fill: none;
		stroke: var(--facet-text-3);
		stroke-width: 2;
		stroke-linecap: round;
	}
	.bar {
		fill: var(--facet-border-strong);
	}
	.bar-accent {
		fill: color-mix(in srgb, var(--facet-accent) 50%, transparent);
	}
	.wire {
		fill: none;
		stroke: var(--facet-border-strong);
		stroke-width: 1.2;
		stroke-dasharray: 3 3;
	}
	.bubble-bg {
		fill: var(--facet-surface-2);
		stroke: var(--facet-accent);
		stroke-width: 1.4;
	}
	.dot {
		fill: var(--facet-accent);
	}
	.spark {
		fill: var(--facet-accent);
		opacity: 0.7;
	}
	.spark-2 {
		opacity: 0.5;
	}

	.pitch {
		display: flex;
		flex-direction: column;
		align-items: center;
		gap: 10px;
	}
	.pitch h2 {
		margin: 0;
		font-family: var(--facet-font-display);
		font-size: 24px;
		font-weight: 600;
		letter-spacing: -0.01em;
		color: var(--facet-text);
	}
	.pitch p {
		margin: 0;
		max-width: 480px;
		font-size: 14px;
		line-height: 1.55;
		color: var(--facet-text-2);
	}

	.examples {
		display: flex;
		flex-direction: column;
		gap: 10px;
		width: 100%;
		max-width: 460px;
	}
	.examples-label {
		font-size: 11px;
		font-weight: 600;
		letter-spacing: 0.08em;
		text-transform: uppercase;
		color: var(--facet-text-3);
	}
	.examples ul {
		margin: 0;
		padding: 0;
		list-style: none;
		display: flex;
		flex-direction: column;
		gap: 8px;
	}
	.examples li {
		font-size: 13.5px;
		line-height: 1.45;
	}
	.examples button,
	.examples span {
		font: inherit;
		font-style: italic;
		color: var(--facet-text-2);
		background: none;
		border: none;
		padding: 0;
	}
	.examples button {
		cursor: pointer;
		transition: color 0.12s ease;
	}
	.examples button:hover {
		color: var(--facet-accent-ink);
		text-decoration: underline;
		text-underline-offset: 3px;
	}
	.examples button:focus-visible {
		outline: 2px solid var(--facet-accent-ink);
		outline-offset: 3px;
		border-radius: var(--facet-r-sm);
	}
</style>
