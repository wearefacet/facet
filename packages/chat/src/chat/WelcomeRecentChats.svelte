<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { getMessagesContext } from '../message-context.js';
	import RelativeTime from './RelativeTime.svelte';
	import { conversationExcerpt } from './conversationExcerpt.js';
	import type { AssistantDriver } from '../driver/AssistantDriver.js';
	import type { Conversation } from '../driver/types.js';

	const messageContext = getMessagesContext();
	const m = $derived(messageContext.current);

	/**
	 * WelcomeRecentChats — the "recent conversations" section of the
	 * assistant welcome page: the last few unarchived conversations of the
	 * surface, one click away.
	 *
	 * Wires an {@link AssistantDriver} to `listConversations` with the same
	 * conventions as the rail: the `context` prop compiles to
	 * `context.<key>__eq` filters so the section lists the conversations of
	 * this surface only, and the list is live-only (no `archived__eq`
	 * filter), ordered by `updated_at DESC` — the newest first, capped at
	 * `limit`.
	 *
	 * The section fetches once on mount — the welcome page remounts each
	 * time it appears (a conversation closes or a new one starts), so every
	 * appearance takes a fresh snapshot. A failed fetch renders nothing:
	 * the welcome page stays clean, and the rail remains the full browser.
	 */
	let {
		driver,
		/** Context filter — each key becomes `context.<key>__eq=<value>`. */
		context = {},
		/** How many conversations to show. */
		limit = 5,
		/** Called when the user picks a conversation. */
		onselect = (_c: Conversation) => {}
	}: {
		driver: AssistantDriver;
		context?: Record<string, unknown>;
		limit?: number;
		onselect?: (conversation: Conversation) => void;
	} = $props();

	let conversations = $state<Conversation[]>([]);
	/** Generation counter for fetches — bumps on every filter change. */
	let fetchSeq = 0;

	const filters = $derived.by(() => {
		const f: Record<string, string> = {};
		for (const [key, value] of Object.entries(context)) {
			f[`context.${key}__eq`] = String(value);
		}
		return f;
	});

	$effect(() => {
		// A response that belongs to an older filter set is discarded — the
		// same guard the selection path in ChatPanel uses.
		const seq = ++fetchSeq;
		driver
			.listConversations({ filters, sort: ['-updated_at'], items: limit })
			.then((result) => {
				if (seq === fetchSeq) conversations = result.data;
			})
			.catch(() => {
				if (seq === fetchSeq) conversations = [];
			});
	});
</script>

{#if conversations.length > 0}
	<div class="recent">
		<span class="recent-label">{m.assistant_welcome_recent_label()}</span>
		<ul>
			{#each conversations as conv (conv.id)}
				<li>
					<button type="button" onclick={() => onselect(conv)} title={conversationExcerpt(conv, m)}>
						<span class="recent-excerpt">{conversationExcerpt(conv, m)}</span>
						<RelativeTime class="recent-time" date={conv.updated_at} />
					</button>
				</li>
			{/each}
		</ul>
	</div>
{/if}

<style>
	.recent {
		display: flex;
		flex-direction: column;
		gap: 10px;
		width: 100%;
		max-width: 460px;
		padding-top: 18px;
		border-top: 1px solid var(--facet-border);
		text-align: left;
	}
	.recent-label {
		font-size: 11px;
		font-weight: 600;
		letter-spacing: 0.08em;
		text-transform: uppercase;
		color: var(--facet-text-3);
	}
	.recent ul {
		margin: 0;
		padding: 0;
		list-style: none;
		display: flex;
		flex-direction: column;
		gap: 2px;
	}
	.recent button {
		display: flex;
		align-items: baseline;
		justify-content: space-between;
		gap: 12px;
		width: 100%;
		padding: 6px 10px;
		font: inherit;
		font-size: 13.5px;
		line-height: 1.45;
		color: var(--facet-text-2);
		background: none;
		border: none;
		border-radius: var(--facet-r-sm);
		cursor: pointer;
		transition:
			background 0.12s ease,
			color 0.12s ease;
	}
	.recent button:hover {
		background: var(--facet-surface-2);
		color: var(--facet-text);
	}
	.recent button:focus-visible {
		outline: 2px solid var(--facet-accent-ink);
		outline-offset: -2px;
	}
	.recent-excerpt {
		min-width: 0;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.recent button :global(.recent-time) {
		flex-shrink: 0;
		font-size: 12px;
		color: var(--facet-text-3);
	}
</style>
