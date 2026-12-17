<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import AppSettingsForm from './AppSettingsForm.svelte';
	import type { AppContent, AppHostingConfig } from '$lib/app/appTypes';
	import { setPermissions } from '$lib/permissions.svelte';
	import { createMockDriver } from '$lib/datasource/mock-seed.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Component tests for the Settings tab form. The form owns one draft;
	 * `onSave`, `onSetStatus`, and `onDelete` are spies, so no backend runs.
	 * The plays pin the flat-patch contract: one sticky Save sends only the
	 * changed fields. The admin wildcard hydrates the global permission store
	 * before the first story mounts, so the Can-gated controls render.
	 * Fixtures rebuild per story — the sync effect would otherwise read edits
	 * leaked from an earlier story. The service-role stories read the mock
	 * driver (the seeded roles carry the connectivity the warning checks).
	 */

	setPermissions({ '*.*': ['*'] });

	/** Automatic address templates configured on the instance. */
	const hosting: AppHostingConfig = [
		{ scheme: 'https', host_pattern: '*.apps.example.test', port: null, exceptions: [] }
	];

	/** Awaits a short delay so a portalled menu can mount (FilterBar pattern). */
	const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

	/** Fresh driver per iframe — the service-role picker reads it. */
	const mockDriver = createMockDriver();

	/** A public (PKCE) web app with one custom origin and redirect domain. */
	function publicApp(): AppContent {
		return {
			slug: 'time-off',
			name: 'Time Off',
			description: 'Leave requests and approvals.',
			client_id: '01J8Z0M8Z3Q7V4XK9P2RNW5T6H',
			client_type: 'public',
			status: 'active',
			allowed_origins: ['https://time-off.apps.example.test', 'https://time.example.com'],
			redirect_uris: [
				'https://time-off.apps.example.test/oauth/callback',
				'https://time.example.com/oauth/callback'
			],
			compatible_roles: ['iam.Roles.time-off-user']
		};
	}

	/** A backend app — the API key section applies. */
	function confidentialApp(): AppContent {
		return { ...publicApp(), client_type: 'confidential' };
	}

	/** A backend app whose service role is set — seeded roles carry `api`. */
	function confidentialAppWithRole(): AppContent {
		return { ...confidentialApp(), service_role_id: 'iam.Roles.admin' };
	}

	/** The args type erases the Mock; every play casts through this shape. */
	type AnyMock = { mock: { calls: unknown[][] } };
	const cbMock = (args: Record<string, unknown>, key: string): AnyMock =>
		args[key] as unknown as AnyMock;

	const baseArgs = () => ({
		appId: 'app-1',
		appHosting: hosting,
		ownerName: 'Alice Admin',
		busy: false,
		driver: mockDriver,
		onSave: fn(async (_patch: Record<string, unknown>) => {}),
		onSetStatus: fn(async (_status: 'active' | 'disabled') => {}),
		onDelete: fn(() => {})
	});

	/** Find a settings section by its element id. */
	function sectionById(canvasElement: HTMLElement, id: string): HTMLElement {
		const el = canvasElement.querySelector<HTMLElement>(`section#${id}`);
		if (!el) throw new Error(`No section with id "${id}"`);
		return el;
	}

	const { Story } = defineMeta({
		title: 'Components/Features/Apps/AppSettingsForm',
		component: AppSettingsForm,
		tags: ['autodocs']
	});
</script>

<Story
	name="Default"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// Every settings section renders.
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_identity() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_authentication() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_address() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_origins() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_launcher() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_assistant() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_danger() })
		).toBeVisible();

		// Identity reads off the document; slug and client id are read-only.
		await expect(canvas.getByLabelText(m.configure_domains_display_name_label())).toHaveValue(
			'Time Off'
		);
		await expect(canvas.getByLabelText(m.configure_apps_slug_label())).toHaveValue('time-off');
		await expect(canvas.getByLabelText(m.configure_apps_slug_label())).toHaveAttribute('readonly');
		await expect(canvas.getByLabelText(m.configure_apps_client_id_label())).toHaveValue(
			'01J8Z0M8Z3Q7V4XK9P2RNW5T6H'
		);
		await expect(canvas.getByLabelText(m.common_description())).toHaveValue(
			'Leave requests and approvals.'
		);
		const identity = sectionById(canvasElement, 'identity');
		await expect(within(identity).getByText('Alice Admin')).toBeVisible();

		// The automatic address renders as the default address.
		const address = sectionById(canvasElement, 'address');
		await expect(within(address).getByText('https://time-off.apps.example.test')).toBeVisible();
		await expect(canvas.getByRole('textbox', { name: /Custom host/ })).toHaveValue('');

		// Automatic origins show as locked chips in both origin editors.
		const origins = sectionById(canvasElement, 'origins');
		await expect(within(origins).getAllByText('https://time-off.apps.example.test').length).toBe(2);
		await expect(within(origins).getAllByText(m.configure_apps_auto_badge()).length).toBe(2);
		// The custom entries remain editable.
		await expect(within(origins).getAllByText('https://time.example.com').length).toBe(2);

		// A clean draft hides the sticky save bar.
		await expect(
			canvas.queryByRole('button', { name: m.configure_apps_save_changes() })
		).toBeNull();

		// A public app carries no API key section.
		await expect(
			canvas.queryByRole('heading', { name: m.configure_apps_apikey_title() })
		).toBeNull();
		await expect(
			canvas.queryByRole('heading', { name: m.configure_apps_service_identity_title() })
		).toBeNull();

		// The danger zone lives at the bottom of the page.
		const danger = sectionById(canvasElement, 'danger');
		await expect(
			within(danger).getByRole('button', { name: m.configure_apps_disable() })
		).toBeVisible();
		await expect(
			within(danger).getByRole('button', { name: m.configure_apps_delete_button() })
		).toBeVisible();
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="EditNameShowsStickyBarAndSendsMinimalPatch"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const nameInput = canvas.getByLabelText(m.configure_domains_display_name_label());
		await userEvent.clear(nameInput);
		await userEvent.type(nameInput, 'Time Off Portal');

		// The sticky bar appears and names the changed section.
		const saveBar = canvas.getByRole('region', { name: m.configure_apps_unsaved_one() });
		await expect(within(saveBar).getByText(m.configure_apps_unsaved_one())).toBeVisible();
		await expect(
			within(saveBar).getByText(new RegExp(m.configure_apps_section_identity()))
		).toBeVisible();
		const identity = sectionById(canvasElement, 'identity');
		await expect(within(identity).getByText(m.configure_apps_modified())).toBeVisible();

		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ name: 'Time Off Portal' });
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="DiscardResetsDraft"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const nameInput = canvas.getByLabelText(m.configure_domains_display_name_label());
		await userEvent.clear(nameInput);
		await userEvent.type(nameInput, 'Changed');
		await expect(canvas.getByRole('button', { name: m.configure_apps_discard() })).toBeVisible();

		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_discard() }));
		await expect(nameInput).toHaveValue('Time Off');
		await expect(
			canvas.queryByRole('button', { name: m.configure_apps_save_changes() })
		).toBeNull();
		await expect(cbMock(args, 'onSave').mock.calls.length).toBe(0);
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="ClearDescriptionSendsNull"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const description = canvas.getByLabelText(m.common_description());
		await userEvent.clear(description);
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ description: null });
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="SaveCustomHostSendsPatch"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// Type a hostname and save: one flat patch carries the host.
		await userEvent.type(canvas.getByRole('textbox', { name: /Custom host/ }), 'hr.example.com');
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ host: 'hr.example.com' });
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="ClearHostSendsNull"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// The fixture carries a host; clearing the input sends `null`, which
		// JSON Merge Patch uses to remove the key.
		const input = canvas.getByRole('textbox', { name: /Custom host/ });
		await expect(input).toHaveValue('hr.example.com');
		await userEvent.clear(input);
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ host: null });
	}}
	args={{ app: { ...publicApp(), host: 'hr.example.com' }, ...baseArgs() }}
/>

<Story
	name="CustomHostRejectsBadShapeLocally"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// A scheme-bearing value fails the local shape check; nothing reaches onSave.
		await userEvent.type(
			canvas.getByRole('textbox', { name: /Custom host/ }),
			'https://hr.example.com'
		);
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await expect(canvas.getByText(/bare lowercase hostname/i)).toBeVisible();
		await expect(cbMock(args, 'onSave').mock.calls.length).toBe(0);
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="HostDisabledForNoAssetApp"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// A no-asset app is never served: no automatic address, and the host
		// input sits disabled with the reason.
		await expect(canvas.getByRole('textbox', { name: /Custom host/ })).toBeDisabled();
		await expect(canvas.getByText(m.configure_apps_host_helper_no_asset())).toBeVisible();
		await expect(canvas.getByText(m.configure_apps_no_auto_address())).toBeVisible();
		await expect(
			canvas.getByRole('switch', { name: m.configure_apps_no_asset_label() })
		).toHaveAttribute('aria-checked', 'true');
	}}
	args={{ app: { ...publicApp(), no_asset: true }, ...baseArgs() }}
/>

<Story
	name="NoAssetClearsStoredHost"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// Turning no_asset on clears the stored host in the same patch.
		await userEvent.click(canvas.getByRole('switch', { name: m.configure_apps_no_asset_label() }));
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ host: null, no_asset: true });
	}}
	args={{ app: { ...publicApp(), host: 'hr.example.com' }, ...baseArgs() }}
/>

<Story
	name="RedirectDomainsKeepAutomaticEntriesOutOfThePatch"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const origins = sectionById(canvasElement, 'origins');
		// Add one custom domain to the editor, then save. The automatic origin
		// is not stored and the patch carries only the custom domains.
		const input = within(origins).getByRole('textbox', {
			name: m.configure_apps_redirect_domains_label()
		});
		await userEvent.type(input, 'https://new.example.com{Enter}');
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({
			redirect_uris: [
				'https://time.example.com/oauth/callback',
				'https://new.example.com/oauth/callback'
			]
		});
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="SaveLauncherFlagsSendsPatch"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// Flip one flag; the patch carries only that changed field.
		await userEvent.click(
			canvas.getByRole('switch', { name: m.configure_apps_no_launcher_label() })
		);
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ no_launcher: true });
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="ClientTypeFlipRevealsApiKeySection"
	parameters={{
		// Reaching the confidential state renders the same embedded
		// ReferencePicker as `ConfidentialShowsApiKeySection`, which carries the
		// picker's known a11y findings. Fix in the picker, then drop this.
		a11y: { test: 'todo' }
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const body = within(document.body);
		// A public app starts with no key section.
		await expect(
			canvas.queryByRole('heading', { name: m.configure_apps_apikey_title() })
		).toBeNull();

		// Flip the client-type select to confidential. The section follows the
		// draft: it appears without a route reload.
		const auth = sectionById(canvasElement, 'authentication');
		await userEvent.click(within(auth).getByRole('combobox'));
		const optionName = m.configure_apps_client_confidential();
		await waitFor(() => expect(body.getByRole('option', { name: optionName })).toBeVisible());
		await userEvent.click(body.getByRole('option', { name: optionName }));
		await sleep(40);

		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_apikey_title() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_service_identity_title() })
		).toBeVisible();
		// No service role yet: generating a key waits for one.
		await expect(canvas.getByText(m.configure_apps_key_needs_role())).toBeVisible();

		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({ client_type: 'confidential' });

		// Close the dropdown before the story ends so the a11y scan runs on the
		// closed DOM (the open listbox carries bits-ui's known findings).
		await userEvent.keyboard('{Escape}');
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="ConfidentialShowsApiKeySection"
	parameters={{
		// A11y backlog: the embedded ReferencePicker carries the violations
		// logged on its own stories (contrast / ARIA structure). Fix there,
		// then remove this override.
		a11y: { test: 'todo' }
	}}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// A confidential app manages its key on this tab.
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_apikey_title() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_service_identity_title() })
		).toBeVisible();
		// No role on the document: Generate waits for one.
		await expect(
			canvas.getByRole('button', { name: m.configure_apps_generate_key() })
		).toBeDisabled();
		await expect(canvas.getByText(m.configure_apps_key_needs_role())).toBeVisible();
		// The assistant section renders for both client types.
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_section_assistant() })
		).toBeVisible();
	}}
	args={{ app: confidentialApp(), ...baseArgs() }}
/>

<Story
	name="ServiceRoleWithoutApiChannelWarns"
	parameters={{ a11y: { test: 'todo' } }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The seeded anonymous role carries no connectivity: the warning names
		// the gap.
		await waitFor(() => {
			expect(canvas.getByText(m.configure_apps_role_no_api_channel())).toBeVisible();
		});
	}}
	args={{
		app: { ...confidentialApp(), service_role_id: 'iam.Roles.anonymous' },
		...baseArgs()
	}}
/>

<Story
	name="ServiceRoleWithApiChannelIsQuiet"
	parameters={{ a11y: { test: 'todo' } }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// admin carries the `api` channel: no issuance warning.
		await waitFor(() => {
			expect(canvas.queryByText(m.configure_apps_role_no_api_channel())).toBeNull();
		});
	}}
	args={{ app: confidentialAppWithRole(), ...baseArgs() }}
/>

<Story
	name="SaveAssistantSendsPatch"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const assistant = sectionById(canvasElement, 'assistant');
		// The defaults read off the document: the flag off, no prompt.
		const toggle = within(assistant).getByRole('switch', {
			name: m.configure_apps_assistant_enable_label()
		});
		await expect(toggle).toHaveAttribute('aria-checked', 'false');
		// Flip the toggle and type the app's own instructions.
		await userEvent.click(toggle);
		const prompt = within(assistant).getByRole('textbox', {
			name: m.configure_apps_assistant_prompt_label()
		});
		await userEvent.type(prompt, 'Answer about the CRM only.');
		// One Save sends exactly the changed fields.
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_save_changes() }));
		await waitFor(() => expect(cbMock(args, 'onSave').mock.calls.length).toBe(1));
		const patch = cbMock(args, 'onSave').mock.calls[0][0] as Record<string, unknown>;
		await expect(patch).toEqual({
			assistant_enabled: true,
			assistant_prompt: 'Answer about the CRM only.'
		});
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="DangerActivateReportsToHost"
	play={async ({ canvasElement, args }) => {
		const danger = sectionById(canvasElement, 'danger');
		// A draft offers Activate in the danger zone.
		await userEvent.click(
			within(danger).getByRole('button', { name: m.configure_apps_activate() })
		);
		await waitFor(() => {
			const calls = cbMock(args, 'onSetStatus').mock.calls;
			expect(calls.length).toBe(1);
			expect(calls[0][0]).toBe('active');
		});
	}}
	args={{ app: { ...publicApp(), status: 'draft' }, ...baseArgs() }}
/>

<Story
	name="DeleteReportsToHost"
	play={async ({ canvasElement, args }) => {
		const danger = sectionById(canvasElement, 'danger');
		// The host confirms before it deletes; the form only reports.
		await userEvent.click(
			within(danger).getByRole('button', { name: m.configure_apps_delete_button() })
		);
		await waitFor(() => expect(cbMock(args, 'onDelete').mock.calls.length).toBe(1));
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>
