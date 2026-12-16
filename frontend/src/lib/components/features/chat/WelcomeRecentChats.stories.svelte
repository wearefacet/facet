<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { fn } from 'storybook/test';
	import WelcomeRecentChats from './WelcomeRecentChats.svelte';
	import { MockAssistantDriver } from '$lib/assistant/index.js';
	import type { Conversation } from '$lib/assistant/index.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Chat/WelcomeRecentChats',
		component: WelcomeRecentChats,
		tags: ['autodocs'],
		args: {
			onselect: fn()
		}
	});
</script>

<script lang="ts">
	import { ulid } from '$lib/assistant/mock/conversation.js';
	import { expect, waitFor, within, userEvent } from 'storybook/test';

	/**
	 * Builds one conversation with a stable id and title and a staggered
	 * `updated_at`, so the cap and the ordering are visible in the rows.
	 */
	function makeConversation(opts?: {
		id?: string;
		title?: string | null;
		kind?: string;
		archived?: boolean;
		minutesAgo?: number;
	}): Conversation {
		const now = Date.now();
		const minutesAgo = opts?.minutesAgo ?? 10;
		// The mock (like the backend api_hash) lifts `context.title` into the
		// flat field, so a seeded title rides in the context.
		const ctx: Record<string, unknown> = { kind: opts?.kind ?? 'workspace' };
		if (opts?.title !== undefined) ctx['title'] = opts.title;
		return {
			id: opts?.id ?? `conv-${ulid()}`,
			session_id: ulid(),
			cache_key: ulid(),
			system_prompt: null,
			context: ctx,
			enabled_tools: [],
			created_at: new Date(now - minutesAgo * 60_000).toISOString(),
			updated_at: new Date(now - minutesAgo * 60_000).toISOString(),
			archived_at: opts?.archived ? new Date(now - 30_000).toISOString() : null,
			active: false,
			title: opts?.title === undefined ? null : opts.title
		};
	}

	function makeDriver(conversations: Conversation[]): MockAssistantDriver {
		const driver = new MockAssistantDriver();
		for (const conv of conversations) driver.seedConversation(conv);
		return driver;
	}
</script>

<Story
	name="CapsAtFiveNewestFirst"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// Seven seeded, five shown: the two oldest rows (Chat 1, Chat 2) are
		// cut, the newest surface first.
		await waitFor(() => {
			expect(canvas.getAllByRole('button').length).toBe(5);
			expect(canvas.queryByRole('button', { name: /Chat 1/ })).toBeNull();
			expect(canvas.queryByRole('button', { name: /Chat 2/ })).toBeNull();
			expect(canvas.getByRole('button', { name: /Chat 7/ })).toBeVisible();
		});

		// The section label renders above the rows.
		expect(canvas.getByText('Recent conversations')).toBeVisible();
	}}
>
	{#snippet template(args)}
		<div
			style="width: 460px; padding: 24px; background: var(--surface); border: 1px solid var(--border); border-radius: var(--r-lg);"
		>
			<WelcomeRecentChats
				driver={makeDriver([
					makeConversation({ title: 'Chat 1', minutesAgo: 70 }),
					makeConversation({ title: 'Chat 2', minutesAgo: 60 }),
					makeConversation({ title: 'Chat 3', minutesAgo: 50 }),
					makeConversation({ title: 'Chat 4', minutesAgo: 40 }),
					makeConversation({ title: 'Chat 5', minutesAgo: 30 }),
					makeConversation({ title: 'Chat 6', minutesAgo: 20 }),
					makeConversation({ title: 'Chat 7', minutesAgo: 10 })
				])}
				onselect={args.onselect}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="OpensThePickedConversation"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// Picking a row hands the conversation object to the callback — the
		// same path a rail row click takes.
		await waitFor(() => {
			expect(canvas.getByRole('button', { name: /Supply order questions/ })).toBeVisible();
		});
		await userEvent.click(canvas.getByRole('button', { name: /Supply order questions/ }));
		await expect(args.onselect).toHaveBeenCalledTimes(1);
		await expect(args.onselect).toHaveBeenCalledWith(
			expect.objectContaining({ id: 'conv-supply' })
		);
	}}
>
	{#snippet template(args)}
		<div
			style="width: 460px; padding: 24px; background: var(--surface); border: 1px solid var(--border); border-radius: var(--r-lg);"
		>
			<WelcomeRecentChats
				driver={makeDriver([
					makeConversation({ id: 'conv-supply', title: 'Supply order questions', minutesAgo: 15 }),
					makeConversation({ title: 'Quarterly totals', minutesAgo: 45 })
				])}
				onselect={args.onselect}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="ScopedAndLiveOnly"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The archived test conversation and the live workspace conversation
		// stay hidden: the section honours the context filter and lists
		// unarchived conversations only.
		await waitFor(() => {
			expect(canvas.getAllByRole('button').length).toBe(1);
			expect(canvas.queryByRole('button', { name: /Archived test chat/ })).toBeNull();
			expect(canvas.queryByRole('button', { name: /Workspace chat/ })).toBeNull();
			expect(canvas.getByRole('button', { name: /Live test chat/ })).toBeVisible();
		});
	}}
>
	{#snippet template(args)}
		<div
			style="width: 460px; padding: 24px; background: var(--surface); border: 1px solid var(--border); border-radius: var(--r-lg);"
		>
			<WelcomeRecentChats
				driver={makeDriver([
					makeConversation({ title: 'Live test chat', kind: 'test', minutesAgo: 10 }),
					makeConversation({ title: 'Archived test chat', kind: 'test', archived: true }),
					makeConversation({ title: 'Workspace chat', kind: 'workspace', minutesAgo: 5 })
				])}
				context={{ kind: 'test' }}
				onselect={args.onselect}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="EmptyListRendersNothing"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// An empty list keeps the welcome page clean: no label, no rows.
		await waitFor(() => {
			expect(canvas.queryByText('Recent conversations')).toBeNull();
			expect(canvas.queryByRole('button')).toBeNull();
		});
	}}
>
	{#snippet template(args)}
		<div
			style="width: 460px; padding: 24px; background: var(--surface); border: 1px solid var(--border); border-radius: var(--r-lg);"
		>
			<WelcomeRecentChats
				driver={new MockAssistantDriver()}
				context={{ kind: 'test' }}
				onselect={args.onselect}
			/>
		</div>
	{/snippet}
</Story>
