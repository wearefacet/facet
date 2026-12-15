<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { page } from '$app/state';
	import { goto } from '$app/navigation';
	import { invalidateAll } from '$app/navigation';
	import { resolve } from '$app/paths';
	import Topbar from '$lib/components/primitives/surfaces/Topbar.svelte';
	import SidebarShell from '$lib/components/primitives/surfaces/SidebarShell.svelte';
	import type { Crumb } from '$lib/components/primitives/surfaces/Topbar.svelte';
	import type { NavDomain } from '$lib/navTypes';
	import {
		ScrollText,
		Boxes,
		Users,
		UserCog,
		KeyRound,
		LayoutTemplate,
		AppWindow,
		ListTree,
		Paperclip,
		Settings2,
		Wrench,
		Package,
		ArrowLeft
	} from '@lucide/svelte';
	import { Tooltip } from 'bits-ui';
	import * as m from '$lib/paraglide/messages';
	import CommandPalette from '$lib/components/features/search/CommandPalette.svelte';
	import type { PaletteCommand } from '$lib/components/features/search/searchGroups.js';
	import WorkspaceAssistant from '$lib/components/features/chat/WorkspaceAssistant.svelte';
	import {
		getAssistantOpen,
		getAssistantDocked,
		setAssistantOpen,
		toggleAssistantOpen,
		toggleAssistantDocked
	} from '$lib/assistantOpen.svelte';
	import { navRail, setNavCollapsed } from '$lib/navState.svelte';
	import { isPreviewActive } from '$lib/previewSession.svelte';
	import { humanizeRoleName, roleDocIdToName } from '$lib/authorization/roleMembership.js';
	import {
		readAssistantDockWidth,
		writeAssistantDockWidth
	} from '$lib/components/features/chat/assistantWindowState.js';

	/**
	 * Configure shell layout.
	 *
	 * One sidebar, five sections (CONFIGURE / APPLICATIONS / ACCESS / SYSTEM /
	 * PLATFORM) per the configure UX brief. The PLATFORM section holds
	 * operator-level technical surfaces and renders only for roles with
	 * wildcard read (the admin marker). The top bar owns context state only —
	 * no draft controls live here, those belong to the builder shell. This
	 * layout is URL-driven: any `/Configure/*` path renders this shell.
	 * Published domains are editable in place; drafts route to the builder
	 * shell (`/Builder/:id`) and leave this shell entirely.
	 *
	 * The sidebar reuses the shared `SidebarShell` chrome (brand, collapse,
	 * user footer) exactly like the live and builder shells — only the middle
	 * nav content differs, provided via the `nav` snippet below.
	 */

	let { data, children }: { data: LayoutData; children: import('svelte').Snippet } = $props();

	import { getActiveRole, getAvailableRoles } from '$lib/role.svelte';
	import { switchActiveRole } from '$lib/auth.svelte';
	import { can } from '$lib/permissions.svelte.js';
	import { availableSections } from '$lib/configure/sections.js';
	import type { ConfigureSectionId } from '$lib/configure/sections.js';
	import { onPermissionRefresh } from '$lib/authorization/permissionRefresh.svelte.js';
	import { bellProps } from '$lib/notifications.svelte';

	type LayoutData = {
		domains: NavDomain[];
		/** Ids of the Configure sections the active role may open (see
		 * `$lib/configure/sections.ts`). Computed by the shell load. */
		configureSections?: string[];
		/** The landing route for a bare `/Configure` visit. */
		configureLanding?: string;
		account?: { id: string; display_name: string } | null;
		activeRole?: string | null;
		availableRoles?: string[];
		connectivity?: string[] | null;
		/** Workspace-assistant availability (`me.assistant.access`) — gates the
		 * top-bar pill and the docked column. The floating window is mounted at
		 * the root layout. */
		assistantAccess?: boolean;
		/** Configured assistant display name (`me.assistant.name`). */
		assistantName?: string;
		/** Whether an AI provider is configured for the installation (`me.assistant
		 * .configured`). `false` keeps the dock visible but disables conversation
		 * creation with an explanatory message. */
		assistantConfigured?: boolean;
	};

	/** The static, paramless Configure routes the sidebar links to. */
	type ConfigureNavRoute =
		| '/Configure/domains'
		| '/Configure/apps'
		| '/Configure/access/roles'
		| '/Configure/access/assignments'
		| '/Configure/access/accounts'
		| '/Configure/access/templates'
		| '/Configure/currencies'
		| '/Configure/packages'
		| '/Configure/audit'
		| '/Configure/platform/indexes'
		| '/Configure/platform/maintenance'
		| '/Configure/platform/artifacts'
		| '/Configure/platform/settings';

	/** One sidebar row — `route` doubles as the active-highlight key. */
	interface ConfigureNavItem {
		label: string;
		route: ConfigureNavRoute;
		icon: typeof Boxes;
		/** Computed after the pathname match below. */
		active?: boolean;
	}

	/** One palette route entry — `icon` is the sidebar row's mark, kebab-case. */
	interface ConfigurePaletteRoute {
		id: string;
		label: string;
		route: ConfigureNavRoute;
		icon?: string;
	}

	// Active/available roles from the reactive store so the Switch Role submenu
	// updates immediately, falling back to the server snapshot before hydration.
	const activeRole = $derived(getActiveRole() ?? data.activeRole ?? null);
	const availableRoles = $derived(getAvailableRoles() ?? data.availableRoles ?? []);

	// The sections the active role may open, read from the live permission
	// store (not the load snapshot) so a role switch re-filters the sidebar
	// and palette without a reload. `availableSections()` is the same table
	// the shell load and the per-section guards use.
	const allowedSectionIds = $derived(new Set(availableSections().map((s) => s.id)));

	const sections = $derived.by(() => {
		const pathname = page.url.pathname;
		// Highlight rule: a section is active when the current pathname starts
		// with the section's root. Sub-items inherit highlight from their
		// parent section. Each group carries the id of the Configure section
		// that gates it (see `$lib/configure/sections.ts`); a group whose id is
		// not in `allowedSectionIds` is dropped, so the sidebar mirrors the
		// per-section gates exactly.
		const all: { id: ConfigureSectionId; label: string; items: ConfigureNavItem[] }[] = [
			{
				id: 'domains',
				label: m.configure_section_configure(),
				items: [
					{ label: m.configure_domains_list_title(), route: '/Configure/domains', icon: Boxes }
				]
			},
			{
				id: 'apps',
				label: m.configure_section_apps(),
				items: [{ label: m.configure_apps_title(), route: '/Configure/apps', icon: AppWindow }]
			},
			{
				id: 'packages',
				label: m.configure_section_packages(),
				items: [
					{
						label: m.configure_packages_nav(),
						route: '/Configure/packages',
						icon: Package
					}
				]
			},
			{
				id: 'access',
				label: m.configure_section_access(),
				items: [
					{ label: m.configure_roles_title(), route: '/Configure/access/roles', icon: KeyRound },
					{
						label: m.configure_assignments_title(),
						route: '/Configure/access/assignments',
						icon: Users
					},
					{
						label: m.configure_accounts_title(),
						route: '/Configure/access/accounts',
						icon: UserCog
					},
					// Role templates are readable on their own grant, not on the
					// section's `update iam.Roles` key: the roles page gates its
					// Templates header link on exactly this read (its degraded banner
					// names it), and the backend list re-checks the grant. An ungated
					// row would render the page's error banner for a steward role the
					// section key lets in without the template read.
					...(can('iam.RoleTemplate', 'read')
						? [
								{
									label: m.configure_templates_title(),
									route: '/Configure/access/templates' as const,
									icon: LayoutTemplate
								}
							]
						: [])
				]
			},
			{
				id: 'audit',
				label: m.configure_section_system(),
				items: [{ label: m.audit_page_header(), route: '/Configure/audit', icon: ScrollText }]
			}
		];
		// PLATFORM - operator-level technical surfaces (settings, index
		// status, artifact browsing). Wildcard read is the admin marker, so
		// the whole section stays hidden for every other role. The settings
		// item is additionally gated on its own doctype read: the settings
		// expose infrastructure details (SMTP host, assistant endpoint) that
		// app-facing roles do not need, and the seed carves
		// core.SystemSettings out of the editor/viewer wildcard read - an
		// ungated item would render a 403 page for them (the permission
		// manifest aggregates `read *.*` without resolving except lists).
		const platform: { id: ConfigureSectionId; label: string; items: ConfigureNavItem[] } = {
			id: 'platform',
			label: m.configure_section_platform(),
			items: [
				...(can('core.SystemSettings', 'read')
					? [
							{
								label: m.system_settings_nav(),
								route: '/Configure/platform/settings' as const,
								icon: Settings2
							}
						]
					: []),
				{
					label: m.platform_indexes_nav(),
					route: '/Configure/platform/indexes',
					icon: ListTree
				},
				{
					label: m.platform_maintenance_nav(),
					route: '/Configure/platform/maintenance',
					icon: Wrench
				},
				{
					label: m.platform_artifacts_nav(),
					route: '/Configure/platform/artifacts',
					icon: Paperclip
				}
			]
		};
		// `audit` renders under the SYSTEM heading only when its own key is
		// held. Currencies is no longer a Configure nav entry — it is reached
		// from a chapter of the system settings page (its route and section
		// guard stay in place so the link keeps working).
		return all
			.concat([platform])
			.filter((section) => allowedSectionIds.has(section.id))
			.map((section) => ({
				...section,
				items: section.items.map((item) => ({
					...item,
					active:
						item.route === '/Configure/audit'
							? pathname.startsWith(item.route)
							: pathname === item.route || pathname.startsWith(item.route + '/')
				}))
			}));
	});

	const crumbs = $derived<Crumb[]>(buildCrumbs(page.url.pathname));

	function buildCrumbs(pathname: string): Crumb[] {
		// The currency catalogue is reached from a chapter of the system
		// settings page (it has no Configure nav entry of its own), so its
		// breadcrumb follows the platform hierarchy: Configure / Platform /
		// Settings / Currencies, matching the settings page's own crumb and
		// linking back to it. The URL stays `/Configure/currencies`.
		if (pathname === '/Configure/currencies' || pathname.startsWith('/Configure/currencies/')) {
			return [
				{ label: 'Configure', href: resolve('/Configure') },
				{ label: 'Platform', href: resolve('/Configure/platform') },
				{ label: m.system_settings_nav(), href: resolve('/Configure/platform/settings') },
				{ label: m.configure_currencies_title() }
			];
		}
		const segs = pathname.split('/').filter(Boolean);
		if (segs.length <= 1) return [{ label: 'Configure' }];
		const crumbs: Crumb[] = segs.map((seg, i) => ({
			label: seg.charAt(0).toUpperCase() + seg.slice(1),
			href: i < segs.length - 1 ? '/' + segs.slice(0, i + 1).join('/') : undefined
		}));
		// The role page carries the role document id (`iam.Roles.{name}`) as
		// the last URL segment. The crumb resolves to the same humanized label
		// the role page header shows; the raw id rides the title attribute so
		// it stays copyable (the rule the app shell's crumb builder applies to
		// document ids).
		if (segs.length === 4 && segs[1] === 'access' && segs[2] === 'roles') {
			const id = segs[3];
			crumbs[3] = { label: humanizeRoleName(roleDocIdToName(id)), title: id };
		}
		return crumbs;
	}

	function navigate(route: ConfigureNavRoute) {
		goto(resolve(route));
	}

	// Exit configure mode — return to the live app.
	function handleExit() {
		goto(resolve('/'));
	}

	// Command palette. There is no nav model here on purpose: the palette's
	// Navigate/Recent/Records groups stay empty, and this command list — the
	// sidebar sections plus the exit — carries the surface instead. Each
	// entry reuses the sidebar's own navigation helper, and the PLATFORM
	// rows keep the sidebar's gates: wildcard read is the admin marker for
	// the section, and the settings item adds its doctype read on top (see
	// the `sections` derivation above for why).
	let paletteOpen = $state(false);

	const paletteCommands = $derived.by<PaletteCommand[]>(() => {
		// The icons reuse the sidebar rows' own Lucide marks (kebab-case), so a
		// palette row and its sidebar twin read as the same destination. The
		// exit has no destination mark — it renders the signature diamond.
		const routes: ConfigurePaletteRoute[] = [];
		if (allowedSectionIds.has('domains')) {
			routes.push({
				id: 'domains',
				label: m.configure_domains_list_title(),
				route: '/Configure/domains',
				icon: 'boxes'
			});
		}
		if (allowedSectionIds.has('apps')) {
			routes.push({
				id: 'apps',
				label: m.configure_apps_title(),
				route: '/Configure/apps',
				icon: 'app-window'
			});
		}
		if (allowedSectionIds.has('packages')) {
			routes.push({
				id: 'packages',
				label: m.configure_packages_nav(),
				route: '/Configure/packages',
				icon: 'package'
			});
		}
		if (allowedSectionIds.has('access')) {
			routes.push(
				{
					id: 'roles',
					label: m.configure_roles_title(),
					route: '/Configure/access/roles',
					icon: 'key-round'
				},
				{
					id: 'assignments',
					label: m.configure_assignments_title(),
					route: '/Configure/access/assignments',
					icon: 'users'
				},
				{
					id: 'accounts',
					label: m.configure_accounts_title(),
					route: '/Configure/access/accounts',
					icon: 'user-cog'
				}
			);
			// The templates twin keeps the sidebar row's own gate (see the
			// access section above): the template read, not the section key.
			if (can('iam.RoleTemplate', 'read')) {
				routes.push({
					id: 'templates',
					label: m.configure_templates_title(),
					route: '/Configure/access/templates',
					icon: 'layout-template'
				});
			}
		}
		if (allowedSectionIds.has('audit')) {
			routes.push({
				id: 'audit',
				label: m.audit_page_header(),
				route: '/Configure/audit',
				icon: 'scroll-text'
			});
		}
		if (allowedSectionIds.has('platform')) {
			if (can('core.SystemSettings', 'read')) {
				routes.push({
					id: 'settings',
					label: m.system_settings_nav(),
					route: '/Configure/platform/settings',
					icon: 'settings-2'
				});
			}
			routes.push({
				id: 'indexes',
				label: m.platform_indexes_nav(),
				route: '/Configure/platform/indexes',
				icon: 'list-tree'
			});
			routes.push({
				id: 'maintenance',
				label: m.platform_maintenance_nav(),
				route: '/Configure/platform/maintenance',
				icon: 'wrench'
			});
			routes.push({
				id: 'artifacts',
				label: m.platform_artifacts_nav(),
				route: '/Configure/platform/artifacts',
				icon: 'paperclip'
			});
		}
		const list: PaletteCommand[] = routes.map((entry) => ({
			id: `configure.${entry.id}`,
			label: entry.label,
			run: () => navigate(entry.route)
		}));
		// The assistant entry mirrors the live palette's action (same label and
		// mark) and its top-bar pill gate: it toggles the same open flag the
		// floating window and the docked column read.
		if (assistantAvailable) {
			list.push({
				id: 'configure.assistant',
				label: m.shortcuts_toggle_assistant(),
				icon: 'sparkles',
				run: toggleAssistantOpen
			});
		}
		list.push({ id: 'configure.exit', label: m.configure_exit_button(), run: handleExit });
		return list;
	});

	// ── Domains list reload on permission refresh ─────────────────────────────────
	onPermissionRefresh(() => invalidateAll());

	// The rail collapse flag is the shared one (`navState.svelte.ts` →
	// `facet.nav.collapsed`): the Configure rail and the live `AppShell` rail
	// keep the same boolean, and an explicit toggle here persists for the
	// live shell too. The root layout hydrates the flag post-mount.

	// The assistant pill mirrors the live shell: it renders only when the
	// account may use the workspace assistant (`me.assistant.access`), and it
	// toggles the same one open flag the floating window reads. The floating
	// window is mounted at the root layout (`AssistantHost`); while docked the
	// column mounts HERE — the host cannot wrap this shell in `AppShell`, so
	// it steps aside (see `AssistantHost`) and this layout owns the column,
	// the same way `AppShell` does on the live routes. A preview session
	// flips the surface to the builder assistant, so the column steps aside
	// too (same gate the root layout applies to its standalone shell). The
	// backend re-checks `assistant_access` on every create and stream.
	const assistantAvailable = $derived(data.assistantAccess ?? false);
	const assistantDockable = $derived(
		assistantAvailable && !isPreviewActive() && getAssistantOpen() && getAssistantDocked()
	);

	// Docked-column width — the same persisted value the host reads on the
	// live routes; the drag handle inside the docked window adjusts it.
	let dockWidth = $state(readAssistantDockWidth());
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastDockWidth = dockWidth;
	$effect(() => {
		if (dockWidth !== lastDockWidth) {
			lastDockWidth = dockWidth;
			writeAssistantDockWidth(dockWidth);
		}
	});

	// Live viewport cap so a width saved on a wide screen never crowds a
	// narrow one — the same clamp the host applies to its shell column.
	// Reserves room for the rail and a usable main column.
	const RESERVED_SHELL_WIDTH = 320;
	const dockColumnWidth = $derived(
		typeof window === 'undefined'
			? dockWidth
			: Math.max(320, Math.min(dockWidth, window.innerWidth - RESERVED_SHELL_WIDTH))
	);
</script>

<!-- Collapsed rail: rows show only their icon, so the label moves to a
	tooltip on the right — same behaviour as the live NavPanel. -->
{#snippet tip(label: string, trigger: import('svelte').Snippet)}
	{#if navRail.collapsed}
		<Tooltip.Provider>
			<Tooltip.Root>
				<Tooltip.Trigger>
					{#snippet child({ props })}
						<span {...props} class="tip-anchor">
							{@render trigger()}
						</span>
					{/snippet}
				</Tooltip.Trigger>
				<Tooltip.Portal>
					<Tooltip.Content class="nav-tooltip" side="right" sideOffset={6}>
						{label}
						<Tooltip.Arrow />
					</Tooltip.Content>
				</Tooltip.Portal>
			</Tooltip.Root>
		</Tooltip.Provider>
	{:else}
		{@render trigger()}
	{/if}
{/snippet}

<div
	class="configure-shell"
	class:rail-collapsed={navRail.collapsed}
	class:docked={assistantDockable}
	style:--dock-width={assistantDockable ? `${dockColumnWidth}px` : undefined}
>
	<SidebarShell
		collapsed={navRail.collapsed}
		ontoggle={setNavCollapsed}
		account={data.account}
		{activeRole}
		{availableRoles}
		connectivity={data.connectivity ?? []}
		onSwitchRole={async (role) => {
			await switchActiveRole(role);
		}}
		variant="lockup"
		title="Facet"
	>
		{#snippet nav()}
			<nav class="sections">
				<!-- Key on the section id, never the heading: `currencies` and
				     `audit` share the SYSTEM label, so a label key collides
				     (`each_key_duplicate`). -->
				{#each sections as section (section.id)}
					<div class="section">
						<span class="section-label">{section.label}</span>
						<ul>
							{#each section.items as item (item.route)}
								<li>
									{#snippet row()}
										<button
											class="nav-item"
											class:active={item.active}
											onclick={() => navigate(item.route)}
											aria-current={item.active ? 'page' : undefined}
										>
											<item.icon size={15} stroke-width={1.9} />
											<span>{item.label}</span>
										</button>
									{/snippet}
									{@render tip(item.label, row)}
								</li>
							{/each}
						</ul>
					</div>
				{/each}
			</nav>

			<div class="configrow">
				<button
					class="nav-item exit"
					onclick={handleExit}
					title={m.configure_exit_title()}
					aria-label={m.configure_exit_aria()}
				>
					<ArrowLeft size={16} stroke-width={1.8} />
					<span>{m.configure_exit_button()}</span>
					<span class="exit-tag">{m.configure_exit_tag()}</span>
				</button>
			</div>
		{/snippet}
	</SidebarShell>

	<!-- Only controls with a working behaviour: the bell is wired through
		`bellProps` (same as the live shell), the search trigger opens the
		Configure palette below, and the assistant pill toggles the workspace
		window when the account may use it. -->
	<Topbar
		{crumbs}
		showSearch
		onsearch={() => (paletteOpen = true)}
		showAssistant={assistantAvailable}
		assistantLabel={data.assistantName}
		assistantOpen={getAssistantOpen()}
		onassistant={toggleAssistantOpen}
		{...bellProps()}
	/>

	<main class="content">
		{@render children?.()}
	</main>

	<!-- Docked workspace assistant: a third column between the rail and the
		main content, mirroring `AppShell`'s docked grid. The host renders
		nothing while docked (no shell composition on Configure), so this is
		the only assistant mount on the page. -->
	{#if assistantDockable}
		<aside class="dock" aria-label={data.assistantName ?? m.assistant_title()}>
			<WorkspaceAssistant
				accountId={data.account?.id ?? ''}
				name={data.assistantName}
				configured={data.assistantConfigured ?? false}
				docked={true}
				ondocktoggle={toggleAssistantDocked}
				bind:dockWidth
				onclose={() => setAssistantOpen(false)}
			/>
		</aside>
	{/if}

	<!-- Own palette instance: the live shell unmounts its one on Configure
		routes, so only this listener answers Cmd/Ctrl+K here. -->
	<CommandPalette bind:open={paletteOpen} commands={paletteCommands} activeDomain="" />
</div>

<style>
	.configure-shell {
		display: grid;
		height: 100vh;
		overflow: hidden;
		grid-template-columns: 252px minmax(0, 1fr);
		grid-template-rows: auto minmax(0, 1fr);
		grid-template-areas: 'side top' 'side main';
		transition: grid-template-columns 0.2s ease;
	}

	.configure-shell.rail-collapsed {
		grid-template-columns: 60px minmax(0, 1fr);
	}

	/* Docked assistant: a third column between the rail and the main content —
	   same grid as `AppShell`'s docked mode. Both rows (top bar and main) share
	   the rail's left column and the dock's column, so the top bar keeps
	   spanning the workspace only. */
	.configure-shell.docked {
		grid-template-columns: 252px var(--dock-width, 420px) minmax(0, 1fr);
		grid-template-areas: 'side dock top' 'side dock main';
		/* Dock-width drags push a new --dock-width every frame; the base
		   grid-column transition would make the column chase the pointer. */
		transition: none;
	}

	.configure-shell.docked.rail-collapsed {
		grid-template-columns: 60px var(--dock-width, 420px) minmax(0, 1fr);
	}

	/* The rail column stacks above the docked assistant column, so the
	   collapsed rail's floating menu (and any overflow it shows) always paints
	   over the assistant, never under it (same rule as `AppShell`). */
	.configure-shell.docked :global(.side) {
		position: relative;
		z-index: 1;
	}

	.dock {
		grid-area: dock;
		min-width: 0;
		min-height: 0;
		overflow: hidden;
		position: relative;
		z-index: 0;
	}

	.sections {
		flex: 1;
		overflow-y: auto;
		padding: 8px 8px 16px;
		display: flex;
		flex-direction: column;
		gap: 18px;
		min-height: 0;
	}

	.section {
		display: flex;
		flex-direction: column;
		gap: 2px;
	}

	.section-label {
		padding: 4px 10px 6px;
		font-family: var(--font-mono);
		font-size: 10.5px;
		font-weight: 600;
		letter-spacing: 0.06em;
		color: var(--text-3);
		text-transform: uppercase;
	}

	ul {
		list-style: none;
		padding: 0;
		margin: 0;
		display: flex;
		flex-direction: column;
		gap: 1px;
	}

	.nav-item {
		display: flex;
		align-items: center;
		gap: 9px;
		padding: 7px 10px;
		border: none;
		border-radius: var(--r-sm);
		background: transparent;
		color: var(--text-2);
		font: inherit;
		font-size: 13px;
		cursor: pointer;
		width: 100%;
		text-align: left;
		transition:
			background 0.12s ease,
			color 0.12s ease;
	}

	.nav-item:hover {
		background: var(--sunken);
		color: var(--text);
	}

	.nav-item.active {
		background: var(--accent-weak);
		color: var(--accent-ink);
	}

	/* ── Collapsed rail ──────────────────────────────────── */
	:global(.rail-collapsed .section-label),
	:global(.rail-collapsed .nav-item span) {
		display: none;
	}

	:global(.rail-collapsed .section-label) {
		text-align: center;
		padding-inline: 0;
	}

	:global(.rail-collapsed .nav-item) {
		justify-content: center;
		padding-inline: 0;
	}

	/* Tooltip anchor wrapper — must not disturb the row layout. */
	.tip-anchor {
		display: block;
	}

	/* Collapsed-rail tooltip, shared with the live NavPanel. */
	:global(.nav-tooltip) {
		background: var(--surface-2);
		color: var(--text);
		border: 1px solid var(--border);
		border-radius: var(--r-sm);
		padding: 6px 9px;
		font-family: var(--font-sans);
		font-size: 12px;
		line-height: 1.4;
		box-shadow: var(--sh-1);
	}

	/* ── Exit to live mode ────────────────────────────────── */
	.configrow {
		margin-top: auto;
		border-top: 1px solid var(--border);
		padding: 8px 8px 12px;
	}

	.configrow .nav-item.exit {
		color: var(--text-2);
	}

	:global(.rail-collapsed .configrow .nav-item span) {
		display: none;
	}

	.exit-tag {
		margin-left: auto;
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
		font-weight: 500;
		flex: none;
	}

	.content {
		grid-area: main;
		overflow-y: auto;
		min-width: 0;
		min-height: 0;
	}
</style>
