<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, within, userEvent, waitFor, fn } from 'storybook/test';
	import CredentialsPanel from './CredentialsPanel.svelte';
	import type { AppContent, AppHostingConfig } from '$lib/app/appTypes';
	import type { DeploymentRow } from '$lib/app/deployments';
	import type { DocumentMeta } from '$lib/datasource/types';
	import { setPermissions } from '$lib/permissions.svelte';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Component tests for the Overview tab body. The panel renders from
	 * props only; every action is a spy, so no backend runs. The admin
	 * wildcard hydrates the global permission store before the first story
	 * mounts, so the Can-gated affordances (deploy, lifecycle) render.
	 * Fixtures rebuild per story — a shared constant would leak edits across
	 * stories.
	 */

	setPermissions({ '*.*': ['*'] });

	const hosting: AppHostingConfig = [
		{ scheme: 'https', host_pattern: '*.apps.example.test', port: null, exceptions: [] }
	];

	function appMeta(id: string): DocumentMeta {
		return {
			id,
			mid: `mid-${id}`,
			domain: 'app',
			doc_type: 'Deployment',
			version: 1,
			schema_version: 1,
			created_at: '2026-10-01T09:00:00Z',
			updated_at: '2026-10-01T09:00:00Z'
		};
	}

	/** A public (PKCE) web app — only the automatic address is configured. */
	function publicApp(): AppContent {
		return {
			slug: 'time-off',
			name: 'Time Off',
			description: 'Leave requests and approvals.',
			client_id: '01J8Z0M8Z3Q7V4XK9P2RNW5T6H',
			client_type: 'public',
			status: 'active',
			owner_id: '01J8Z0M8Z3OWNER',
			allowed_origins: ['https://time-off.apps.example.test'],
			redirect_uris: ['https://time-off.apps.example.test/oauth/callback'],
			compatible_roles: ['iam.Roles.time-off-user'],
			grants: [
				{
					target: 'crm.Contact',
					actions: [
						{ name: 'read', required: true },
						{ name: 'create', required: true },
						{ name: 'update', required: true }
					]
				},
				{ target: 'crm.Company', actions: [{ name: 'read', required: true }] },
				{ target: 'iam.Account', actions: [{ name: 'read', required: false }] }
			]
		};
	}

	/** A managed app — Facet serves it, so the deployment panel applies. */
	function managedApp(): AppContent {
		return {
			...publicApp(),
			host: 'time.company.tld',
			active_deployment: 'app.Deployment.dep-2'
		};
	}

	/** A draft app — the lifecycle offers Activate, not Disable. */
	function draftApp(): AppContent {
		return { ...publicApp(), status: 'draft' };
	}

	/** A disabled app — the lifecycle offers Re-enable. */
	function disabledApp(): AppContent {
		return { ...publicApp(), status: 'disabled' };
	}

	/** One deployment history row; `fileCount` drives the files label. */
	function row(id: string, revision: number, note: string, fileCount: number): DeploymentRow {
		return {
			meta: appMeta(id),
			data: {
				app_id: 'app.App.app-1',
				revision,
				note,
				spa: true,
				files: Array.from({ length: fileCount }, (_, i) => ({ path: `f${i}.js` }))
			}
		};
	}

	/** The args type erases the Mock; every play casts through this shape. */
	type AnyMock = { mock: { calls: unknown[][] } };
	const cbMock = (args: Record<string, unknown>, key: string): AnyMock =>
		args[key] as unknown as AnyMock;

	const baseArgs = () => ({
		appHosting: hosting,
		ownerName: 'Alice Admin',
		onActivateDeployment: fn(async (_row: DeploymentRow) => {}),
		onSetStatus: fn(async (_status: 'active' | 'disabled') => {}),
		onDeploy: fn(() => {})
	});

	const { Story } = defineMeta({
		title: 'Components/Features/Apps/CredentialsPanel',
		component: CredentialsPanel,
		tags: ['autodocs']
	});
</script>

<Story
	name="Default"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The overview renders the four cards.
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_live_deployment_title() })
		).toBeVisible();
		await expect(canvas.getByRole('heading', { name: m.configure_identity_title() })).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_access_title() })
		).toBeVisible();
		await expect(
			canvas.getByRole('heading', { name: m.configure_apps_lifecycle_title() })
		).toBeVisible();

		// Identity rows render from the document content.
		await expect(canvas.getByText('Time Off')).toBeVisible();
		await expect(canvas.getByText('time-off')).toBeVisible();
		await expect(canvas.getByText('01J8Z0M8Z3Q7V4XK9P2RNW5T6H')).toBeVisible();
		await expect(canvas.getByText('Alice Admin')).toBeVisible();
		await expect(canvas.getByText('Leave requests and approvals.')).toBeVisible();
		// The Edit link goes to Settings.
		await expect(canvas.getByRole('link', { name: m.configure_apps_edit_link() })).toBeVisible();

		// Access summarizes the grants and the automatic address.
		const access = canvas
			.getByRole('heading', { name: m.configure_apps_access_title() })
			.closest('section') as HTMLElement;
		await expect(
			within(access).getByText(m.configure_apps_grants_doctypes_count({ count: 3 }))
		).toBeVisible();
		await expect(
			within(access).getByText(m.configure_apps_grants_summary({ domains: 2, actions: 3 }))
		).toBeVisible();
		await expect(within(access).getByText('Crm · 2')).toBeVisible();
		await expect(within(access).getByText('Iam · 1')).toBeVisible();
		await expect(within(access).getByText(m.configure_apps_origins_auto_none())).toBeVisible();
		await expect(within(access).getByText('iam.Roles.time-off-user')).toBeVisible();

		// Unmanaged: the deployment card shows the empty state and the deploy action.
		await expect(canvas.getByText(m.configure_apps_no_active_deployment())).toBeVisible();
		await expect(
			canvas.getByRole('button', { name: m.configure_apps_deploy_button() })
		).toBeVisible();

		// Lifecycle: an active app offers Disable.
		const lifecycle = canvas
			.getByRole('heading', { name: m.configure_apps_lifecycle_title() })
			.closest('section') as HTMLElement;
		await expect(within(lifecycle).getByText(m.configure_apps_status_active())).toBeVisible();
		await expect(
			within(lifecycle).getByRole('button', { name: m.configure_apps_disable_app_button() })
		).toBeVisible();
		// Deletion lives on the Settings tab.
		await expect(
			canvas.queryByRole('button', { name: m.configure_apps_delete_button() })
		).toBeNull();
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="ManagedDeploymentPanel"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The active build shows revision, note, file count, SPA flag.
		await expect(canvas.getByText('r2')).toBeVisible();
		await expect(canvas.getByText('fix login bug')).toBeVisible();
		await expect(canvas.getByText(/2 files/)).toBeVisible();
		await expect(canvas.getByText('SPA')).toBeVisible();
		// The automatic address is the primary link.
		await expect(canvas.getByText('time-off.apps.example.test')).toBeVisible();
		// History starts closed; the toggle reveals the non-active row.
		await expect(canvas.queryByText(m.configure_apps_history_title())).toBeNull();
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_view_history() }));
		await expect(canvas.getByText(m.configure_apps_history_title())).toBeVisible();
		await expect(canvas.getByText('r1')).toBeVisible();
		await expect(canvas.getByText('first upload')).toBeVisible();
		await expect(canvas.getByRole('button', { name: m.configure_apps_activate() })).toBeVisible();
		// The deploy affordance is visible.
		await expect(
			canvas.getByRole('button', { name: m.configure_apps_deploy_button() })
		).toBeVisible();
	}}
	args={{
		app: managedApp(),
		deployments: [row('dep-2', 2, 'fix login bug', 2), row('dep-1', 1, 'first upload', 1)],
		...baseArgs()
	}}
/>

<Story
	name="CustomHostWhenNoAutomaticAddress"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// Without an app_hosting config, the custom host is the primary address.
		await expect(canvas.getByText('time.company.tld')).toBeVisible();
	}}
	args={{
		app: managedApp(),
		deployments: [row('dep-2', 2, 'fix login bug', 2)],
		...baseArgs(),
		appHosting: []
	}}
/>

<Story
	name="ActivateHistoryRow"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// Roll back: history opens on click, then Activate targets that row.
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_view_history() }));
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_activate() }));
		await waitFor(() => expect(cbMock(args, 'onActivateDeployment').mock.calls.length).toBe(1));
		const called = cbMock(args, 'onActivateDeployment').mock.calls[0][0] as DeploymentRow;
		await expect(called.meta.id).toBe('dep-1');
	}}
	args={{
		app: managedApp(),
		deployments: [row('dep-2', 2, 'fix login bug', 2), row('dep-1', 1, 'first upload', 1)],
		...baseArgs()
	}}
/>

<Story
	name="ActivateInFlightDisables"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The row that activates right now cannot be activated again.
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_view_history() }));
		await expect(canvas.getByRole('button', { name: m.configure_apps_activate() })).toBeDisabled();
	}}
	args={{
		app: managedApp(),
		deployments: [row('dep-2', 2, 'fix login bug', 2), row('dep-1', 1, 'first upload', 1)],
		activatingId: 'dep-1',
		...baseArgs()
	}}
/>

<Story
	name="DraftOffersActivate"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const lifecycle = canvas
			.getByRole('heading', { name: m.configure_apps_lifecycle_title() })
			.closest('section') as HTMLElement;
		await expect(within(lifecycle).getByText(m.configure_apps_status_draft())).toBeVisible();
		await userEvent.click(
			within(lifecycle).getByRole('button', { name: m.configure_apps_activate() })
		);
		await waitFor(() => {
			const calls = cbMock(args, 'onSetStatus').mock.calls;
			expect(calls.length).toBe(1);
			expect(calls[0][0]).toBe('active');
		});
	}}
	args={{ app: draftApp(), ...baseArgs() }}
/>

<Story
	name="DisabledOffersReenable"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const lifecycle = canvas
			.getByRole('heading', { name: m.configure_apps_lifecycle_title() })
			.closest('section') as HTMLElement;
		await expect(within(lifecycle).getByText(m.configure_apps_status_disabled())).toBeVisible();
		await userEvent.click(
			within(lifecycle).getByRole('button', { name: m.configure_apps_reenable() })
		);
		await waitFor(() => {
			const calls = cbMock(args, 'onSetStatus').mock.calls;
			expect(calls.length).toBe(1);
			expect(calls[0][0]).toBe('active');
		});
	}}
	args={{ app: disabledApp(), ...baseArgs() }}
/>

<Story
	name="ActiveCanBeDisabled"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		await userEvent.click(
			canvas.getByRole('button', { name: m.configure_apps_disable_app_button() })
		);
		await waitFor(() => {
			const calls = cbMock(args, 'onSetStatus').mock.calls;
			expect(calls.length).toBe(1);
			expect(calls[0][0]).toBe('disabled');
		});
	}}
	args={{ app: publicApp(), ...baseArgs() }}
/>

<Story
	name="NoDescriptionOffersEdit"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// An app without a description points the operator at Settings.
		await expect(canvas.getByText(m.configure_apps_no_description())).toBeVisible();
		await expect(
			canvas.getByRole('link', { name: m.configure_apps_add_description() })
		).toBeVisible();
	}}
	args={{ app: { ...publicApp(), description: undefined }, ...baseArgs() }}
/>

<Story
	name="NoAssetAppHasNoDeployment"
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// A no-asset app is never served: no deploy button, and the card
		// explains why.
		await expect(canvas.getByText(m.configure_apps_host_helper_no_asset())).toBeVisible();
		await expect(
			canvas.queryByRole('button', { name: m.configure_apps_deploy_button() })
		).toBeNull();
	}}
	args={{ app: { ...publicApp(), no_asset: true }, ...baseArgs() }}
/>

<Story
	name="DeployOpensFlow"
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		// The deploy affordance is navigation only; the host resolves the route.
		await userEvent.click(canvas.getByRole('button', { name: m.configure_apps_deploy_button() }));
		await waitFor(() => expect(cbMock(args, 'onDeploy').mock.calls.length).toBe(1));
	}}
	args={{
		app: managedApp(),
		deployments: [row('dep-2', 2, 'fix login bug', 2)],
		...baseArgs()
	}}
/>
