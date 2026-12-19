<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, fn, userEvent, within } from 'storybook/test';
	import MfaConfirmScreen from './MfaConfirmScreen.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Auth/MfaConfirmScreen',
		component: MfaConfirmScreen,
		tags: ['autodocs'],
		args: {
			onsubmit: fn(),
			onCancel: fn()
		}
	});
</script>

<Story name="Default">
	{#snippet template()}
		<MfaConfirmScreen />
	{/snippet}
</Story>

<Story
	name="WithError"
	args={{
		error: 'Recent confirmation is invalid',
		onsubmit: fn(),
		onCancel: fn()
	}}
>
	{#snippet template(args)}
		<MfaConfirmScreen error={args.error} onsubmit={args.onsubmit} onCancel={args.onCancel} />
	{/snippet}
</Story>

<Story
	name="SubmitsPassword"
	args={{ onsubmit: fn(), onCancel: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByRole('button', { name: /continue/i })).toBeDisabled();
		await userEvent.type(canvas.getByLabelText(/current password/i), 'correct horse battery');
		await userEvent.click(canvas.getByRole('button', { name: /continue/i }));
		await expect(args.onsubmit).toHaveBeenCalledWith('correct horse battery');
		await expect(args.onCancel).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<MfaConfirmScreen onsubmit={args.onsubmit} onCancel={args.onCancel} />
	{/snippet}
</Story>

<Story
	name="CancelLeavesFlow"
	args={{ onsubmit: fn(), onCancel: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		await userEvent.click(canvas.getByRole('button', { name: /back to sign in/i }));
		await expect(args.onCancel).toHaveBeenCalledOnce();
		await expect(args.onsubmit).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<MfaConfirmScreen onsubmit={args.onsubmit} onCancel={args.onCancel} />
	{/snippet}
</Story>
