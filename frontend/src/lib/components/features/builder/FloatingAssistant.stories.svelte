<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, userEvent, waitFor, within } from 'storybook/test';
	import FloatingAssistant from './FloatingAssistant.svelte';
	import FloatingAssistantFixture from './FloatingAssistantFixture.svelte';
	import { MockAssistantDriver } from '$lib/assistant/index.js';

	const { Story } = defineMeta({
		title: 'Components/Features/Builder/FloatingAssistant',
		component: FloatingAssistant,
		tags: ['autodocs'],
		// A11y backlog (audit 22 — see .storybook/preview.ts): axe violations
		// on this surface (contrast / ARIA structure). Fix, then remove.
		parameters: { a11y: { test: 'todo' } }
	});

	/** Draft domain id the stories scope the builder assistant to. */
	const draftDomain = '_abc';

	/**
	 * Builds a MockAssistantDriver for the builder surface. The dock story
	 * asserts window chrome only — no scripted turn — so the constructor
	 * defaults (the full script set) are enough.
	 */
	function makeDriver(): MockAssistantDriver {
		return new MockAssistantDriver();
	}
</script>

<script lang="ts">
	import { clearAssistantStorage } from '../chat/assistantWindowState.js';

	// Bump to re-mount the fixture after a reset — each play starts from a
	// clean hydration, whichever story ran before it.
	let remounts = $state(0);

	// Fresh driver instance for every play (see `resetPlay`). The template
	// snippet reads this binding.
	let driver = $state(makeDriver());

	/**
	 * Resets everything a play leaves behind: the persisted assistant window
	 * state (open, docked, dock width) and the driver's in-memory store. This
	 * page is long-lived and shared (`isolate: false` in `vite.config.ts`) —
	 * stories and retry attempts run against the same module state, so a
	 * retry must not inherit a docked flag from a failed attempt.
	 */
	function resetPlay(): void {
		clearAssistantStorage();
		driver = makeDriver();
	}

	/** Waits out the `{#key}` re-mount: the swap flushes on a microtask, and
	 * a query issued in the same tick can still reach the outgoing fixture.
	 * One macrotask later every pending render + mount effect has run. */
	function settle(ms = 50): Promise<void> {
		return new Promise((resolve) => setTimeout(resolve, ms));
	}
</script>

<!--
	The dock story mirrors the workspace surface's `DockPutsAssistantInShellColumn`:
	the builder chat is the same `AssistantWindow` shell, so docking must behave
	identically — one shell, one window, the column between the rail and the
	main content, and the floating window back on undock.
-->

<Story
	name="DockPutsAssistantInShellColumn"
	play={async ({ canvasElement }) => {
		resetPlay();
		remounts++;
		await settle();
		const canvas = within(canvasElement);

		await userEvent.click(
			await waitFor(() => canvas.getByRole('button', { name: 'Toggle assistant' }))
		);
		const win = await waitFor(() => canvas.getByRole('dialog', { name: 'Assistant' }));
		const winScope = within(win);

		// Floating by default: the window offers Maximize and a dock action.
		await expect(winScope.getByRole('button', { name: 'Maximize assistant' })).toBeInTheDocument();
		await userEvent.click(winScope.getByRole('button', { name: 'Dock assistant to the side' }));

		// Docked: the same dialog now lives inside the shell's dock column, and
		// the floating-only controls (Maximize / Collapse) are gone. The docked
		// mount is a fresh instance, so re-query the dialog.
		await waitFor(() => {
			expect(canvas.getByRole('dialog', { name: 'Assistant' }).closest('.dock')).not.toBeNull();
		});
		// Regression guard: docking must not duplicate the shell/page. The layout
		// renders ONE shell — standalone or docked, never both.
		await expect(canvas.getAllByRole('main').length).toBe(1);
		await expect(canvas.getAllByText('Builder page').length).toBe(1);
		await expect(canvas.getAllByRole('dialog', { name: 'Assistant' }).length).toBe(1);
		const dockedWin = canvas.getByRole('dialog', { name: 'Assistant' });
		const dockedScope = within(dockedWin);
		await expect(
			dockedScope.getByRole('button', { name: 'Undock assistant (floating window)' })
		).toBeInTheDocument();
		await expect(
			dockedScope.queryByRole('button', { name: 'Maximize assistant' })
		).not.toBeInTheDocument();

		// The docked column is in-flow chrome: no floating tier. A plain
		// `z-index: 0` (or auto) on a static box is what keeps the rail's
		// floating menus above it.
		const z = getComputedStyle(dockedWin).zIndex;
		await expect(z === '0' || z === 'auto').toBe(true);
		await expect(getComputedStyle(dockedWin).position).toBe('static');

		// Undock returns the floating window with its controls.
		await userEvent.click(
			dockedScope.getByRole('button', { name: 'Undock assistant (floating window)' })
		);
		await waitFor(() => {
			expect(canvas.getByRole('dialog', { name: 'Assistant' }).closest('.dock')).toBeNull();
		});
		await expect(
			within(canvas.getByRole('dialog', { name: 'Assistant' })).getByRole('button', {
				name: 'Maximize assistant'
			})
		).toBeInTheDocument();
	}}
>
	{#snippet template()}
		<div class="frame">
			{#key remounts}
				<FloatingAssistantFixture {draftDomain} {driver} />
			{/key}
		</div>
	{/snippet}
</Story>

<Story name="Bare">
	{#snippet template()}
		<div class="frame frame-bare">
			<FloatingAssistant {draftDomain} {driver} />
		</div>
	{/snippet}
</Story>

<style>
	.frame {
		position: relative;
		width: 100%;
		height: 80vh;
		min-height: 560px;
		overflow: hidden;
		background: var(--bg, var(--surface));
	}

	/* Bare mounts the window alone (no shell) against a page backdrop. */
	.frame-bare {
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
	}
</style>
