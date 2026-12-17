<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, fn, userEvent, within } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import DeviceApprovalScreen from './DeviceApprovalScreen.svelte';
	import { consentAcmePortal, consentMultipleRoles } from './mockConsentData';
	import type { ConsentScreen as ConsentScreenData } from './oauthTypes';

	const { Story } = defineMeta({
		title: 'Components/Features/Auth/DeviceApprovalScreen',
		component: DeviceApprovalScreen,
		tags: ['autodocs'],
		args: {
			onsubmit: fn(),
			onapprove: fn(),
			ondeny: fn()
		},
		// A11y backlog (audit 22 — see .storybook/preview.ts): the consent step
		// renders ConsentScreen, whose violations are tracked on its own stories.
		parameters: { a11y: { test: 'todo' } }
	});

	// The page maps the lookup payload to the consent shape: the device flow
	// carries no authorize query, so `state` and `requested_scope` stay null.
	const deviceConsentSingle: ConsentScreenData = {
		app: consentAcmePortal.app,
		roles: consentAcmePortal.roles,
		ineligible_roles: [],
		state: null,
		requested_scope: null
	};

	const deviceConsentMultiple: ConsentScreenData = {
		app: consentMultipleRoles.app,
		roles: consentMultipleRoles.roles,
		ineligible_roles: [],
		state: null,
		requested_scope: null
	};
	const warningFull = m.apps_device_warning_full({ ip: '203.0.113.7', ua: 'opencode/1.4.2' });
</script>

<Story
	name="EnterCode"
	args={{ initialCode: 'bcdf-ghjk' }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// The pre-fill renders in the canonical dashed uppercase form.
		const input = canvas.getByLabelText(m.apps_device_code_label());
		await expect(input).toHaveValue('BCDF-GHJK');
		// The field is full: further typing keeps the shape (capped at 8).
		await userEvent.type(input, 'xy');
		await expect(input).toHaveValue('BCDF-GHJK');
		// Continue emits the normalized code — a pre-fill never auto-submits.
		await expect(args.onsubmit).not.toHaveBeenCalled();
		await userEvent.click(canvas.getByRole('button', { name: m.apps_device_continue() }));
		await expect(args.onsubmit).toHaveBeenCalledWith('BCDFGHJK');
	}}
>
	{#snippet template(args)}
		<DeviceApprovalScreen step="enter" initialCode={args.initialCode} onsubmit={args.onsubmit} />
	{/snippet}
</Story>

<Story
	name="EnterCodeFiltersInput"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const input = canvas.getByLabelText(m.apps_device_code_label());
		// Vowels, digits, and separators never reach the field; the dash
		// inserts itself after the fourth character.
		await userEvent.type(input, 'ab2cd-fgh');
		await expect(input).toHaveValue('BCDF-GH');
	}}
>
	{#snippet template()}
		<DeviceApprovalScreen step="enter" />
	{/snippet}
</Story>

<Story
	name="EnterCodeShapeError"
	args={{ onsubmit: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// An incomplete code cannot reach the lookup: the inline shape error
		// shows and nothing is emitted.
		const input = canvas.getByLabelText(m.apps_device_code_label());
		await userEvent.type(input, 'bcdf');
		await userEvent.click(canvas.getByRole('button', { name: m.apps_device_continue() }));
		await expect(canvas.getByText(m.apps_device_code_invalid())).toBeVisible();
		await expect(args.onsubmit).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<DeviceApprovalScreen step="enter" onsubmit={args.onsubmit} />
	{/snippet}
</Story>

<Story
	name="EnterCodeRejected"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The lookup outcome (unknown, expired, or already-used code) renders
		// inline on the entry step; the form stays usable for a retry.
		await expect(canvas.getByText(m.apps_device_code_rejected())).toBeVisible();
		const input = canvas.getByLabelText(m.apps_device_code_label());
		await expect(input).toBeEnabled();
	}}
>
	{#snippet template()}
		<DeviceApprovalScreen
			step="enter"
			error={m.apps_device_code_rejected()}
			initialCode="BCDF-GHJK"
		/>
	{/snippet}
</Story>

<Story
	name="ConsentSingleRole"
	args={{ onapprove: fn(), ondeny: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// The requester disclosure renders above the role election.
		await expect(canvas.getByText(warningFull)).toBeVisible();
		// No redirect disclosure on the device surface.
		await expect(
			canvas.queryByText(m.apps_redirect_text({ uri: 'https://portal.acme.example/callback' }))
		).toBeNull();
		// The single role is auto-elected; Approve emits the choice.
		await userEvent.click(canvas.getByRole('button', { name: m.apps_device_approve() }));
		await expect(args.onapprove).toHaveBeenCalledWith({ role_id: 'production_editor' });
	}}
>
	{#snippet template(args)}
		<DeviceApprovalScreen
			step="consent"
			consent={deviceConsentSingle}
			warning={warningFull}
			onapprove={args.onapprove}
			ondeny={args.ondeny}
		/>
	{/snippet}
</Story>

<Story
	name="ConsentDeny"
	args={{ onapprove: fn(), ondeny: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// Deny emits without a role election.
		await userEvent.click(canvas.getByRole('button', { name: m.apps_device_deny() }));
		await expect(args.ondeny).toHaveBeenCalled();
		await expect(args.onapprove).not.toHaveBeenCalled();
	}}
>
	{#snippet template(args)}
		<DeviceApprovalScreen
			step="consent"
			consent={deviceConsentSingle}
			warning={m.apps_device_warning_ip({ ip: '203.0.113.7' })}
			onapprove={args.onapprove}
			ondeny={args.ondeny}
		/>
	{/snippet}
</Story>

<Story
	name="ConsentMultipleRoles"
	args={{ onapprove: fn(), ondeny: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// No role is pre-elected; approval requires an explicit choice.
		const approve = canvas.getByRole('button', { name: m.apps_device_approve() });
		await expect(approve).toBeDisabled();
		const editorRadio = canvas.getByLabelText('Editor', { exact: false });
		await userEvent.click(editorRadio);
		await userEvent.click(approve);
		await expect(args.onapprove).toHaveBeenCalledWith({ role_id: 'editor' });
	}}
>
	{#snippet template(args)}
		<DeviceApprovalScreen
			step="consent"
			consent={deviceConsentMultiple}
			warning={m.apps_device_warning_unknown()}
			onapprove={args.onapprove}
			ondeny={args.ondeny}
		/>
	{/snippet}
</Story>

<Story
	name="Approved"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The terminal state points the user back to the device.
		await expect(
			canvas.getByRole('heading', { name: m.apps_device_approved_title() })
		).toBeVisible();
		await expect(canvas.getByText(m.apps_device_approved_sub())).toBeVisible();
	}}
>
	{#snippet template()}
		<DeviceApprovalScreen step="approved" />
	{/snippet}
</Story>

<Story
	name="Denied"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByRole('heading', { name: m.apps_device_denied_title() })).toBeVisible();
		await expect(canvas.getByText(m.apps_device_denied_sub())).toBeVisible();
	}}
>
	{#snippet template()}
		<DeviceApprovalScreen step="denied" />
	{/snippet}
</Story>
