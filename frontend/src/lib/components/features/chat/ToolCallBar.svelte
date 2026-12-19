<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import {
		Wrench,
		Search,
		Check,
		Loader,
		AlertCircle,
		AlertTriangle,
		ChevronRight,
		Plus,
		Pencil,
		Trash2,
		List,
		Eye,
		ShieldCheck,
		BookOpen,
		Compass,
		Link,
		History,
		Upload,
		Download,
		Layers,
		User,
		Activity
	} from '@lucide/svelte';
	import { describeToolCall, type ToolCallIcon } from '$lib/assistant/tool-call-display.js';

	type Status = 'running' | 'ok' | 'error';

	const ICONS: Record<ToolCallIcon, typeof Wrench> = {
		plus: Plus,
		pencil: Pencil,
		trash: Trash2,
		search: Search,
		list: List,
		eye: Eye,
		shield: ShieldCheck,
		book: BookOpen,
		compass: Compass,
		link: Link,
		history: History,
		upload: Upload,
		download: Download,
		layers: Layers,
		user: User,
		activity: Activity,
		wrench: Wrench
	};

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

	const display = $derived(describeToolCall({ name, result, status }));
	const ToolIcon = $derived(ICONS[icon ?? display.icon] ?? Wrench);
	const StatusIcon = $derived(
		status === 'running'
			? Loader
			: display.tone === 'danger'
				? AlertCircle
				: display.tone === 'warn'
					? AlertTriangle
					: Check
	);

	const hasResult = $derived(typeof result === 'string' && result.length > 0);
	const hasDetail = $derived(typeof detail === 'string' && detail.length > 0);
	const hasBody = $derived(hasResult || hasDetail);
</script>

<details class="trace" data-status={status} data-tone={display.tone}>
	<summary class="trace-head">
		<span class="trace-icon" data-tone={display.tone} aria-hidden="true">
			<ToolIcon size={15} />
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
				<StatusIcon size={12} />
			</span>
			<span class="trace-status-label">{display.statusLabel}</span>
		</span>
		{#if hasBody}
			<span class="trace-chevron" aria-hidden="true">
				<ChevronRight size={13} stroke-width={1.9} />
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
		font-family: var(--font-sans);
		font-size: 12.5px;
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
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
		background: var(--sunken);
	}

	.trace-icon {
		display: inline-flex;
		align-items: center;
		justify-content: center;
		width: 30px;
		height: 30px;
		border-radius: var(--r);
		background: var(--sunken);
		color: var(--text-2);
		flex-shrink: 0;
	}
	.trace-icon[data-tone='warn'] {
		background: var(--warn-weak);
		color: var(--warn);
	}
	.trace-icon[data-tone='danger'] {
		background: var(--danger-weak);
		color: var(--danger);
	}

	.trace-text {
		display: flex;
		flex-wrap: wrap;
		align-items: baseline;
		gap: 2px 6px;
		min-width: 0;
	}

	.trace-label {
		color: var(--text);
		font-weight: 600;
	}

	.trace-context {
		color: var(--text-3);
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
		color: var(--ok);
	}
	.trace-status[data-tone='warn'] {
		color: var(--warn);
	}
	.trace-status[data-tone='danger'] {
		color: var(--danger);
	}
	.trace-status[data-tone='running'] {
		color: var(--text-2);
	}

	.trace-status-icon {
		display: inline-flex;
	}

	.trace-status-icon.spin :global(svg) {
		animation: trace-spin 0.8s linear infinite;
	}

	.trace-chevron {
		flex-shrink: 0;
		color: var(--text-3);
		transition: transform 0.12s ease;
	}
	.trace[open] .trace-chevron {
		transform: rotate(90deg);
	}

	/* ── Body — technical name, arguments, and full output ───────────────── */
	.trace-body {
		border-top: 1px solid var(--border);
		background: var(--sunken);
	}

	.trace-tech {
		display: flex;
		flex-wrap: wrap;
		align-items: baseline;
		gap: 2px 10px;
		padding: 8px 12px 0;
		font-family: var(--font-mono);
		font-size: 11px;
		line-height: 1.5;
		color: var(--text-3);
	}
	.trace-tech:last-child {
		padding-bottom: 10px;
	}

	.trace-tech-name {
		color: var(--text-2);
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
		font-family: var(--font-mono);
		font-size: 11.5px;
		line-height: 1.5;
		color: var(--text-2);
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
