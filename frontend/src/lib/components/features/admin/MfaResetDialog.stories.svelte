<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, fn, userEvent, within } from 'storybook/test';
	import MfaResetDialog from './MfaResetDialog.svelte';

	const { Story } = defineMeta({
		title: 'Components/Features/Admin/MfaResetDialog',
		component: MfaResetDialog,
		tags: ['autodocs'],
		args: {
			open: true,
			onconfirm: fn()
		}
	});
</script>

<!--
	Bits UI Dialog portals into `document.body` — the plays query
	`within(document.body)`. The dialog mounts open (open arg).
-->

<Story
	name="Password is the default confirmation"
	play={async () => {
		const body = within(document.body);
		await expect(body.getByText('Reset MFA?')).toBeVisible();
		const password = body.getByRole('radio', { name: 'Password' }) as HTMLInputElement;
		const mfa = body.getByRole('radio', { name: 'MFA code' }) as HTMLInputElement;
		await expect(password.checked).toBe(true);
		await expect(mfa.checked).toBe(false);
		await expect(body.getByLabelText(/your password/i)).toBeVisible();
		await expect(body.getByRole('button', { name: 'Reset MFA' })).toBeDisabled();
	}}
/>

<Story
	name="Password confirmation carries the password"
	args={{ onconfirm: fn() }}
	play={async ({ args }) => {
		const body = within(document.body);
		await userEvent.type(body.getByLabelText(/your password/i), 'correct horse battery');
		await userEvent.click(body.getByRole('button', { name: 'Reset MFA' }));
		await expect(args.onconfirm).toHaveBeenCalledWith({
			kind: 'password',
			value: 'correct horse battery'
		});
	}}
>
	{#snippet template(args)}
		<MfaResetDialog open={args.open} onconfirm={args.onconfirm} />
	{/snippet}
</Story>

<Story
	name="MFA code confirmation carries the code"
	args={{ onconfirm: fn() }}
	play={async ({ args }) => {
		const body = within(document.body);
		await userEvent.click(body.getByRole('radio', { name: 'MFA code' }));
		await userEvent.type(body.getByLabelText(/your current mfa or backup code/i), ' 123456 ');
		await userEvent.click(body.getByRole('button', { name: 'Reset MFA' }));
		await expect(args.onconfirm).toHaveBeenCalledWith({ kind: 'mfa_code', value: '123456' });
	}}
>
	{#snippet template(args)}
		<MfaResetDialog open={args.open} onconfirm={args.onconfirm} />
	{/snippet}
</Story>

<Story
	name="Backend refusal renders inside the dialog"
	args={{ error: 'Recent confirmation is invalid', onconfirm: fn() }}
	play={async () => {
		const body = within(document.body);
		await expect(body.getByRole('alert')).toHaveTextContent('Recent confirmation is invalid');
	}}
>
	{#snippet template(args)}
		<MfaResetDialog open={args.open} error={args.error} onconfirm={args.onconfirm} />
	{/snippet}
</Story>
