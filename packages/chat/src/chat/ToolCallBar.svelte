<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { getMessagesContext } from '../message-context.js';
	import Icon from './Icon.svelte';
	import { describeToolCall, type ToolCallIcon } from './tool-call-display.js';

	const messageContext = getMessagesContext();
	const m = $derived(messageContext.current);

	type Status = 'running' | 'ok' | 'error';

	/** Per-tool icon key → the package icon set. Keys map 1:1 to `Icon` names. */
	const ICONS = {
		plus: 'plus',
		pencil: 'pencil',
		trash: 'trash',
		search: 'search',
		list: 'list',
		eye: 'eye',
		shield: 'shield',
		book: 'book',
		compass: 'compass',
		link: 'link',
		history: 'history',
		upload: 'upload',
		download: 'download',
		layers: 'layers',
		user: 'user',
		activity: 'activity',
		wrench: 'wrench'
	} as const satisfies Record<ToolCallIcon, string>;

	let {
		name,
		detail,
		result,
		status = 'ok',
		icon = undefined
	}: {
		/** Internal tool name, e.g. "create_document". */
		name: string;
		/** Technical argument summary — kept inside the expanded body. */
		detail?: string;
		/**
		 * Full tool output (often JSON or long technical text). Used to derive
		 * the human sentence above and rendered in the collapsible body below.
		 */
		result?: string;
		/** Status of the tool call. */
		status?: Status;
		/** Optional icon override. Defaults to the per-tool icon mapping. */
		icon?: ToolCallIcon;
	} = $props();

	const display = $derived(describeToolCall({ name, result, status }, m));
	const ToolIcon = $derived(ICONS[icon ?? display.icon] ?? 'wrench');
	const StatusIcon = $derived(
		status === 'running'
			? 'loader'
			: display.tone === 'danger'
				? 'alert-circle'
				: display.tone === 'warn'
					? 'alert-triangle'
					: 'check'
	);

	const hasResult = $derived(typeof result === 'string' && result.length > 0);
	const hasDetail = $derived(typeof detail === 'string' && detail.length > 0);
	const hasBody = $derived(hasResult || hasDetail);
</script>

<details class="trace" data-status={status} data-tone={display.tone}>
	<summary class="trace-head">
		<span class="trace-icon" data-tone={display.tone} aria-hidden="true">
			<Icon name={ToolIcon} size={15} />
		</span>
		<span class="trace-text">
			<span class="trace-label">{display.label}</span>
			{#if display.context}
				<span class="trace-context">{display.context}</span>
			{/if}
		</span>
		<span class="trace-spacer"></span>
		<span class="trace-status" data-tone={display.tone}>
			<span class="trace-status-icon" class:spin={status === 'running'} aria-hidden="true">
				<Icon name={StatusIcon} size={12} />
			</span>
			<span class="trace-status-label">{display.statusLabel}</span>
		</span>
		{#if hasBody}
			<span class="trace-chevron" aria-hidden="true">
				<Icon name="chevron-right" size={13} strokeWidth={1.9} />
			</span>
		{/if}
	</summary>
	{#if hasBody}
		<div class="trace-body">
			<div class="trace-tech">
				<span class="trace-tech-name">{name}</span>
				{#if hasDetail}
					<span class="trace-tech-detail">{detail}</span>
				{/if}
			</div>
			{#if hasResult}
				<pre class="trace-result"><code>{result}</code></pre>
			{/if}
		</div>
	{/if}
</details>

<style>
	/* ── ToolCallBar — human summary + technical disclosure body ─────────── */
	.trace {
		display: block;
		font-family: var(--facet-font-sans);
		font-size: 12.5px;
		color: var(--facet-text-2);
		background: var(--facet-surface-2);
		border: 1px solid var(--facet-border);
		border-radius: var(--facet-r-lg);
		margin-bottom: 9px;
		overflow: hidden;
	}

	.trace-head {
		display: flex;
		align-items: center;
		gap: 11px;
		padding: 9px 12px;
		list-style: none;
		cursor: pointer;
		user-select: none;
		transition: background 0.12s ease;
	}
	/* Suppress the default disclosure marker — we render our own chevron. */
	.trace-head::-webkit-details-marker {
		display: none;
	}
	.trace-head:hover {
		background: var(--facet-sunken);
	}

	.trace-icon {
		display: inline-flex;
		align-items: center;
		justify-content: center;
		width: 30px;
		height: 30px;
		border-radius: var(--facet-r);
		background: var(--facet-sunken);
		color: var(--facet-text-2);
		flex-shrink: 0;
	}
	.trace-icon[data-tone='warn'] {
		background: var(--facet-warn-weak);
		color: var(--facet-warn);
	}
	.trace-icon[data-tone='danger'] {
		background: var(--facet-danger-weak);
		color: var(--facet-danger);
	}

	.trace-text {
		display: flex;
		flex-wrap: wrap;
		align-items: baseline;
		gap: 2px 6px;
		min-width: 0;
	}

	.trace-label {
		color: var(--facet-text);
		font-weight: 600;
	}

	.trace-context {
		color: var(--facet-text-3);
		overflow-wrap: anywhere;
	}

	.trace-spacer {
		flex: 1;
	}

	.trace-status {
		display: inline-flex;
		align-items: center;
		gap: 5px;
		font-size: 12px;
		font-weight: 600;
		flex-shrink: 0;
	}

	.trace-status[data-tone='ok'] {
		color: var(--facet-ok);
	}
	.trace-status[data-tone='warn'] {
		color: var(--facet-warn);
	}
	.trace-status[data-tone='danger'] {
		color: var(--facet-danger);
	}
	.trace-status[data-tone='running'] {
		color: var(--facet-text-2);
	}

	.trace-status-icon {
		display: inline-flex;
	}

	.trace-status-icon.spin :global(svg) {
		animation: trace-spin 0.8s linear infinite;
	}

	.trace-chevron {
		flex-shrink: 0;
		color: var(--facet-text-3);
		transition: transform 0.12s ease;
	}
	.trace[open] .trace-chevron {
		transform: rotate(90deg);
	}

	/* ── Body — technical name, arguments, and full output ───────────────── */
	.trace-body {
		border-top: 1px solid var(--facet-border);
		background: var(--facet-sunken);
	}

	.trace-tech {
		display: flex;
		flex-wrap: wrap;
		align-items: baseline;
		gap: 2px 10px;
		padding: 8px 12px 0;
		font-family: var(--facet-font-mono);
		font-size: 11px;
		line-height: 1.5;
		color: var(--facet-text-3);
	}
	.trace-tech:last-child {
		padding-bottom: 10px;
	}

	.trace-tech-name {
		color: var(--facet-text-2);
		font-weight: 600;
		flex-shrink: 0;
	}

	.trace-tech-detail {
		overflow-wrap: anywhere;
	}

	.trace-result {
		margin: 0;
		padding: 8px 12px 10px;
		overflow: auto;
		max-height: 240px;
		white-space: pre-wrap;
		word-break: break-word;
		font-family: var(--facet-font-mono);
		font-size: 11.5px;
		line-height: 1.5;
		color: var(--facet-text-2);
	}
	.trace-result code {
		font-family: inherit;
		white-space: inherit;
	}

	@keyframes trace-spin {
		to {
			transform: rotate(360deg);
		}
	}

	@media (prefers-reduced-motion: reduce) {
		.trace-status-icon.spin :global(svg) {
			animation: none;
		}
		.trace-chevron {
			transition: none;
		}
	}
</style>
