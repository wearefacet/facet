<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { untrack } from 'svelte';
	import { flattenNavDoctypes, type NavDomain, type NavDoctype } from '$lib/navTypes';
	import { Tooltip, Popover } from 'bits-ui';
	import { ChevronDown, ChevronRight, Search, Pin, Settings } from '@lucide/svelte';
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import DoctypeIcon from '../data/DoctypeIcon.svelte';
	import SidebarShell from './SidebarShell.svelte';
	import { availableSections, landingRoute } from '$lib/configure/sections.js';
	import { getCount, getCountsVersion, loadForDomain } from '$lib/navCounts.svelte';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import '../shared.css';
	import type { IdentityProps } from './IdentityProps.js';

	let {
		collapsed = false,
		ontoggle = (_c: boolean) => {},
		/** Driver-derived domain model. When omitted, the component does not render the domain selector. */
		domains = undefined,
		/** Id of the domain shown as active in the selector. Two-way bindable. */
		activeDomainId = $bindable(''),
		/** Qualified name of the highlighted doctype in the list. */
		activeDoctype = undefined,
		account = undefined,
		activeRole = undefined,
		availableRoles = [] as string[],
		connectivity = undefined as string[] | undefined,
		onSwitchRole = async (_role: string) => {},
		/** Called when the user toggles a doctype's pinned state. */
		onpin = (_qualified: string) => {},
		/** Driver used to fetch per-doctype counts lazily when a domain becomes
		 *  active. When omitted, counts are never fetched and badges show `—`. */
		driver = undefined,

		children
	}: {
		/** Whether the panel is collapsed to rail mode. */
		collapsed?: boolean;
		/** Called when the user clicks the collapse toggle. */
		ontoggle?: (collapsed: boolean) => void;
		/** Driver-derived domain model. When omitted, the component does not render the domain selector. */
		domains?: NavDomain[];
		/** Id of the domain shown as active in the selector. Two-way bindable. */
		activeDomainId?: string;
		/** Qualified name of the highlighted doctype in the list. */
		activeDoctype?: string;
		/** Called when the user toggles a doctype's pinned state. */
		onpin?: (qualified: string) => void;
		/** Driver used to fetch per-doctype counts lazily when a domain becomes
		 *  active. When omitted, counts are never fetched and badges show `—`. */
		driver?: DataDriver;

		children?: import('svelte').Snippet;
		/** Authenticated account, active role and role switching. */
	} & IdentityProps = $props();

	function handleConfigure() {
		goto(resolve(landingRoute() ?? '/'));
	}

	// The domain disclosure is a native <details>. It must close when the user
	// picks a domain or clicks elsewhere: without this it stays open over the
	// doctype list.
	let domainSwitch = $state<HTMLDetailsElement>();

	function closeDomainSwitch() {
		domainSwitch?.removeAttribute('open');
	}

	function handleWindowPointerDown(event: PointerEvent): void {
		if (!domainSwitch?.open) return;
		if (event.target instanceof Node && domainSwitch.contains(event.target)) return;
		closeDomainSwitch();
	}

	function handleWindowKeydown(event: KeyboardEvent): void {
		if (event.key !== 'Escape' || !domainSwitch?.open) return;
		closeDomainSwitch();
	}

	// True when the active role may open at least one Configure section. The
	// entry stays hidden for a role holding none of the section keys, so it
	// never routes to a shell that would redirect straight back.
	const configureAvailable = $derived(availableSections().length > 0);

	// Each domain row is a real `<a href>`: SvelteKit intercepts a plain click
	// (client-side navigation), while the browser handles Ctrl/Cmd-click and
	// middle-click natively (new tab). The local `activeDomainId` write gives
	// the doctype list immediate feedback before navigation lands; the root
	// layout's URL-sync effect re-confirms the same value. The write is skipped
	// for a modified click, because the current tab does not navigate then.
	function handleDomainClick(event: MouseEvent, id: string) {
		if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0)
			return;
		activeDomainId = id;
		// A plain click navigates the current tab — close the disclosure so it
		// does not linger over the next domain's doctype list.
		closeDomainSwitch();
	}

	const activeDomain = $derived(
		domains && domains.length > 0
			? (domains.find((d) => d.id === activeDomainId) ?? domains[0])
			: undefined
	);

	// Doctypes the user pinned, in their original order, and the rest. Pinning
	// is a top-level concept: nested composition children render inside their
	// parent's subtree and carry no pin control.
	const pinnedDoctypes = $derived(
		activeDomain ? activeDomain.doctypes.filter((dt) => dt.pinned) : []
	);
	const unpinnedDoctypes = $derived(
		activeDomain ? activeDomain.doctypes.filter((dt) => !dt.pinned) : []
	);

	function handlePin(dt: NavDoctype) {
		onpin(dt.qualified);
	}

	// Route params for the live listing route `/{domain}/{doctype}`. The route
	// segment is the doctype id (the `qualified` suffix after the first dot),
	// never the display label — a multi-word label (`Field Lab`) is not a valid
	// doctype id. `resolve` substitutes params verbatim, so the value is encoded.
	function doctypeHrefParams(domain: NavDomain, dt: NavDoctype) {
		const dot = dt.qualified.indexOf('.');
		const doctype = dot >= 0 ? dt.qualified.slice(dot + 1) : dt.qualified;
		return { domain: encodeURIComponent(domain.id), doctype: encodeURIComponent(doctype) };
	}

	// ── Tree expansion ─────────────────────────────────────────────────
	// Subtrees start expanded — the builder must see child doctypes without an
	// extra click — and the caret collapses a branch. Keyed by qualified name;
	// an absent key means "expanded".
	let subtreeCollapsed = $state<Record<string, boolean>>({});

	function toggleSubtree(e: MouseEvent, qualified: string) {
		e.preventDefault();
		e.stopPropagation();
		subtreeCollapsed[qualified] = !subtreeCollapsed[qualified];
	}

	// Keep the active doctype's branch visible: when the highlight moves into
	// a collapsed subtree (e.g. via the search popover), re-expand its
	// ancestors. The write is untracked so the effect never re-runs on its own
	// mutation (workflow.md → "The equality-guard trap in writeback effects").
	$effect(() => {
		const active = activeDoctype;
		const domain = activeDomain;
		if (!active || !domain) return;
		const ancestors: string[] = [];
		const walk = (list: NavDoctype[], chain: string[]): boolean => {
			for (const dt of list) {
				if (dt.qualified === active) {
					ancestors.push(...chain);
					return true;
				}
				if (dt.children?.length && walk(dt.children, [...chain, dt.qualified])) return true;
			}
			return false;
		};
		if (walk(domain.doctypes, []) && ancestors.length > 0) {
			untrack(() => {
				for (const q of ancestors) delete subtreeCollapsed[q];
			});
		}
	});

	// ── Doctype search ────────────────────────────────────────────────
	// The sidebar shows a compact button; clicking it opens a floating input
	// (Popover) that filters the doctype list client-side. A query flattens
	// the tree: matches render flat so a child hit is visible without its
	// parent's context.
	let searchOpen = $state(false);
	let searchQuery = $state('');

	const flatDoctypes = $derived(activeDomain ? flattenNavDoctypes(activeDomain.doctypes) : []);
	const filteredFlat = $derived(filterDoctypes(flatDoctypes));
	const filteredPinnedDoctypes = $derived(filteredFlat.filter((dt) => dt.pinned));
	const filteredUnpinnedDoctypes = $derived(filteredFlat.filter((dt) => !dt.pinned));

	function filterDoctypes(list: NavDoctype[]): NavDoctype[] {
		const q = searchQuery.trim().toLowerCase();
		if (!q) return list;
		return list.filter(
			(dt) => dt.label.toLowerCase().includes(q) || dt.qualified.toLowerCase().includes(q)
		);
	}

	// Lazy count fetch: when the active domain changes (or on first mount),
	// request counts for that domain's doctypes in parallel. Doctypes already
	// fetched or in-flight are skipped by `loadForDomain`. No fetch issues when
	// `driver` is absent (e.g. the static mockup story).
	//
	// The plain-`let` shadow prevents redundant calls when the effect re-runs
	// with the same domain and counts version, following the codebase's
	// writeback-effect convention. Reading the counts version keeps the effect
	// subscribed to cache invalidations: an import completion bumps it, and
	// the re-run refetches the dropped entries without a navigation (F02-02).
	// Reading `driver` keeps the effect subscribed to its identity, not to
	// `domains` (which the user can mutate).
	let lastLoadedKey: string | undefined;
	$effect(() => {
		const id = activeDomain?.id;
		const countsVersion = getCountsVersion();
		if (!driver || !id) return;
		const loadedKey = `${id}:${countsVersion}`;
		if (loadedKey === lastLoadedKey) return;
		lastLoadedKey = loadedKey;
		const doctypes = flatDoctypes;
		if (doctypes.length === 0) return;
		void loadForDomain(driver, doctypes);
	});
</script>

<svelte:window onpointerdown={handleWindowPointerDown} onkeydown={handleWindowKeydown} />

<SidebarShell
	{collapsed}
	{ontoggle}
	{account}
	{activeRole}
	{availableRoles}
	{connectivity}
	{onSwitchRole}
	variant="lockup"
	title="Facet"
>
	{#snippet nav()}
		<!-- ── Domain selector ──────────────────────────────── -->
		<!-- A native disclosure holding real links. Every domain row is an
		     `<a href>`: the browser context menu offers "open in a new tab",
		     and Ctrl/Cmd-click and middle-click work without extra code. -->
		{#if domains}
			<details class="domain-switch" data-testid="domain-switch" bind:this={domainSwitch}>
				<summary class="domain" aria-label={m.nav_domain_select_aria()}>
					<span class="dot" style={activeDomain ? `background:${activeDomain.color}` : ''}></span>
					<div class="tx">
						<div class="t">{activeDomain ? activeDomain.label : ''}</div>
						<div class="s">
							{m.nav_domain_summary({
								domains: domains.length,
								doctypes: activeDomain ? flattenNavDoctypes(activeDomain.doctypes).length : 0
							})}
						</div>
					</div>
					<span class="chev"><ChevronDown size={14} stroke-width={2} /></span>
				</summary>
				<ul class="domain-dropdown menu-surface">
					{#each domains as d (d.id)}
						<li>
							<a
								class="domain-item menu-item"
								class:domain-item-active={d.id === activeDomainId}
								href={resolve('/[domain=notApi]', { domain: d.id })}
								aria-current={d.id === activeDomainId ? 'page' : undefined}
								onclick={(e) => handleDomainClick(e, d.id)}
							>
								<span class="dot" style={`background:${d.color}`}></span>
								<span class="domain-item-label">{d.label}</span>
								<span class="domain-item-count">{flattenNavDoctypes(d.doctypes).length}</span>
							</a>
						</li>
					{/each}
				</ul>
			</details>
		{/if}

		<!-- ── Nav search ───────────────────────────────────── -->
		<!-- With the rail open the sidebar has room for a real search field: it
		     filters the doctype list in place, so no second floating search bar
		     opens. The collapsed rail keeps the compact button + popover. -->
		{#if collapsed}
			<Popover.Root bind:open={searchOpen}>
				<Popover.Trigger class="navsearch-btn" aria-label={m.nav_search_doctype_aria()}>
					<Search size={14} stroke-width={2} />
				</Popover.Trigger>
				<Popover.Portal>
					<Popover.Content class="navsearch-pop" side="right" align="start" sideOffset={8}>
						<div class="navsearch-field">
							<Search size={14} stroke-width={2} />
							<input
								type="search"
								class="navsearch-input"
								placeholder={m.nav_search_doctype_placeholder()}
								bind:value={searchQuery}
							/>
						</div>
						{#if searchQuery.trim() && activeDomain}
							<ul class="navsearch-results">
								{#each filteredPinnedDoctypes as dt (dt.qualified)}
									<li>
										<a
											href={resolve(
												'/[domain=notApi]/[doctype]',
												doctypeHrefParams(activeDomain, dt)
											)}>{dt.label}</a
										>
									</li>
								{/each}
								{#each filteredUnpinnedDoctypes as dt (dt.qualified)}
									<li>
										<a
											href={resolve(
												'/[domain=notApi]/[doctype]',
												doctypeHrefParams(activeDomain, dt)
											)}>{dt.label}</a
										>
									</li>
								{/each}
								{#if filteredPinnedDoctypes.length === 0 && filteredUnpinnedDoctypes.length === 0}
									<li class="navsearch-empty">{m.nav_search_empty()}</li>
								{/if}
							</ul>
						{/if}
					</Popover.Content>
				</Popover.Portal>
			</Popover.Root>
		{:else}
			<div class="navsearch-inline">
				<Search size={14} stroke-width={2} />
				<input
					type="search"
					class="navsearch-input"
					placeholder={m.nav_search_doctype_placeholder()}
					aria-label={m.nav_search_doctype_aria()}
					bind:value={searchQuery}
				/>
			</div>
		{/if}

		<!-- ── Navigation ───────────────────────────────────── -->
		<nav class="nav">
			{#snippet row(dt: NavDoctype, domain: NavDomain, depth: number, tree: boolean)}
				{#if collapsed}
					<Tooltip.Provider>
						<Tooltip.Root>
							<Tooltip.Trigger>
								{#snippet child({ props })}
									<a
										{...props}
										href={resolve('/[domain=notApi]/[doctype]', doctypeHrefParams(domain, dt))}
										class="nav-btn"
										class:on={dt.qualified === activeDoctype}
										aria-label={dt.label}
									>
										<DoctypeIcon icon={dt.icon} color={dt.color} active />
									</a>
								{/snippet}
							</Tooltip.Trigger>
							<Tooltip.Portal>
								<Tooltip.Content class="tooltip-pop" side="right" sideOffset={6}>
									{dt.label}
									<Tooltip.Arrow />
								</Tooltip.Content>
							</Tooltip.Portal>
						</Tooltip.Root>
					</Tooltip.Provider>
				{:else}
					<a
						href={resolve('/[domain=notApi]/[doctype]', doctypeHrefParams(domain, dt))}
						class="nav-btn"
						class:has-pin={tree && depth === 0}
						class:on={dt.qualified === activeDoctype}
						aria-label={dt.label}
						style:padding-left={depth > 0 ? `${10 + depth * 16}px` : undefined}
					>
						{#if tree}
							{#if dt.children?.length}
								<button
									class="tw"
									class:open={!subtreeCollapsed[dt.qualified]}
									aria-expanded={!subtreeCollapsed[dt.qualified]}
									aria-label={!subtreeCollapsed[dt.qualified]
										? m.nav_tree_collapse()
										: m.nav_tree_expand()}
									title={!subtreeCollapsed[dt.qualified]
										? m.nav_tree_collapse()
										: m.nav_tree_expand()}
									onclick={(e) => toggleSubtree(e, dt.qualified)}
								>
									<ChevronRight size={12} stroke-width={2} />
								</button>
							{:else}
								<span class="tw tw-none"></span>
							{/if}
						{/if}
						<DoctypeIcon icon={dt.icon} color={dt.color} active />
						<span class="lbl">{dt.label}</span><span class="ct"
							>{getCount(dt.qualified) ?? '—'}</span
						>
						{#if tree && depth === 0}
							<button
								class="pin-btn"
								title={dt.pinned ? m.nav_unpin() : m.nav_pin()}
								aria-label={dt.pinned
									? m.nav_unpin_aria({ name: dt.label })
									: m.nav_pin_aria({ name: dt.label })}
								onclick={(e) => {
									e.preventDefault();
									e.stopPropagation();
									handlePin(dt);
								}}
							>
								<Pin class={dt.pinned ? 'pin' : 'pin-ic'} size={13} />
							</button>
						{/if}
					</a>
					{#if tree && dt.children?.length && !subtreeCollapsed[dt.qualified]}
						{#each dt.children as child (child.qualified)}
							{@render row(child, domain, depth + 1, true)}
						{/each}
					{/if}
				{/if}
			{/snippet}

			{#if activeDomain && searchQuery.trim()}
				{#if filteredPinnedDoctypes.length > 0}
					<div class="grp"><span class="gl"></span>{m.nav_group_pinned()}</div>
					{#each filteredPinnedDoctypes as dt (dt.qualified)}
						{@render row(dt, activeDomain, 0, false)}
					{/each}
				{/if}
				<div class="grp"><span class="gl"></span>{m.nav_group_doctypes()}</div>
				{#each filteredUnpinnedDoctypes as dt (dt.qualified)}
					{@render row(dt, activeDomain, 0, false)}
				{/each}
				{#if filteredFlat.length === 0}
					<div class="navsearch-inline-empty">
						{m.nav_search_inline_empty({ query: searchQuery.trim() })}
					</div>
				{/if}
			{:else if activeDomain && pinnedDoctypes.length > 0}
				<div class="grp"><span class="gl"></span>{m.nav_group_pinned()}</div>
				{#each pinnedDoctypes as dt (dt.qualified)}
					{@render row(dt, activeDomain, 0, true)}
				{/each}
			{/if}

			{#if activeDomain && (unpinnedDoctypes.length > 0 || searchQuery.trim())}
				<div class="grp"><span class="gl"></span>{m.nav_group_doctypes()}</div>
				{#each unpinnedDoctypes as dt (dt.qualified)}
					{@render row(dt, activeDomain, 0, true)}
				{/each}
			{/if}

			<!-- Configure opens for any role holding at least one section key
			     (see `$lib/configure/sections.ts`); the shell then filters the
			     sidebar and guards each section. An access steward who holds no
			     schema write still reaches the Configure surfaces they own. -->
			{#if configureAvailable}
				<div class="configrow">
					<button
						class="nav-btn"
						onclick={handleConfigure}
						title={m.nav_configure()}
						aria-label={m.nav_configure()}
					>
						<Settings class="ic" size={16} stroke-width={1.8} />
						<span class="lbl">{m.nav_configure()}</span>
						<span
							class="ct"
							style="font-size: 9.5px; letter-spacing: 0.04em; text-transform: uppercase"
							>{m.nav_configure_admin()}</span
						>
					</button>
				</div>
			{/if}
		</nav>
	{/snippet}
	{@render children?.()}
</SidebarShell>

<style>
	/* ── Collapsed rail hiding ────────────────────────────── */
	/* The collapsed rail hides the domain label and its chevron. The summary
	   keeps an `aria-label`, so the disclosure still has an accessible name. */
	:global(.rail-collapsed .domain .tx),
	:global(.rail-collapsed .domain .chev),
	:global(.rail-collapsed .grp),
	:global(.rail-collapsed .nav-btn .lbl),
	:global(.rail-collapsed .nav-btn .ct),
	:global(.rail-collapsed .nav-btn .pin),
	:global(.rail-collapsed .nav-btn .tw),
	:global(.rail-collapsed .nav-btn .pin-btn) {
		display: none;
	}

	:global(.rail-collapsed .domain) {
		justify-content: center;
		padding: 9px 0;
	}

	:global(.rail-collapsed .nav-btn) {
		justify-content: center;
		padding: 9px 0;
	}

	/* In the collapsed rail the disclosure opens as a floating panel: the rail
	   is too narrow for the list. `position: fixed` takes the panel out of the
	   rail's `overflow: hidden` clipping (`.side`), which would otherwise cut
	   it at the 60px rail edge — reading as if the docked assistant painted
	   over it. The collapsed rail always sits at the viewport's left edge, so
	   the panel opens just right of it; `top: auto` keeps the panel at its
	   static position — right under the summary row. */
	/* Specificity note: the base `.domain-dropdown` rule below compiles to
	   `.domain-dropdown.svelte-<hash>` — (0,2,0), a tie with a plain
	   `.rail-collapsed .domain-dropdown` override that also loses on source
	   order. The extra `.domain-switch` ancestor keeps this override ahead. */
	:global(.rail-collapsed .domain-switch .domain-dropdown) {
		position: fixed;
		left: calc(60px + 6px);
		right: auto;
		width: 220px;
		top: auto;
	}

	/* ── Domain ───────────────────────────────────────────── */
	/* The summary renders the closed disclosure row. The `display` of the
	   native marker is removed so the row keeps its layout. */
	.domain-switch {
		position: relative;
	}

	:global(.domain) {
		margin: 12px 12px 8px;
		padding: 8px 10px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		display: flex;
		align-items: center;
		gap: 9px;
		background: var(--surface-2);
		cursor: pointer;
		font: inherit;
		color: inherit;
		text-align: left;
		width: calc(100% - 24px);
		list-style: none;
	}

	:global(.domain)::-webkit-details-marker {
		display: none;
	}

	:global(.domain:hover) {
		border-color: var(--border-strong);
	}

	:global(.domain:focus-visible) {
		outline: 2px solid var(--accent);
		outline-offset: 2px;
	}

	.domain-switch[open] :global(.domain) {
		border-color: var(--accent);
		box-shadow: 0 0 0 3px var(--accent-weak);
	}

	:global(.domain .dot) {
		width: 9px;
		height: 9px;
		border-radius: 3px;
		background: var(--dt-shipment);
		transform: rotate(45deg);
		flex: none;
	}

	:global(.domain .t) {
		font-weight: 600;
		font-size: 13px;
		white-space: nowrap;
	}

	:global(.domain .s) {
		font-size: 11px;
		color: var(--text-3);
	}

	:global(.domain .chev) {
		margin-left: auto;
		color: var(--text-3);
		display: flex;
		align-items: center;
		transition: transform 0.15s;
	}

	.domain-switch[open] :global(.domain .chev) {
		transform: rotate(180deg);
	}

	/* ── Domain dropdown — the in-flow list under the disclosure ── */
	/* The list scrolls inside the panel: `overflow` on an ancestor would
	   otherwise clip it. */
	.domain-dropdown {
		position: absolute;
		top: calc(100% - 4px);
		left: 12px;
		right: 12px;
		z-index: 200;
		max-height: 320px;
		overflow-y: auto;
		margin: 0;
	}

	.domain-dropdown li {
		list-style: none;
	}

	.domain-dropdown a {
		text-decoration: none;
		color: inherit;
	}

	.menu-item.domain-item {
		gap: 10px;
		margin: 0;
	}

	.domain-item.domain-item-active {
		background: var(--accent-weak);
		color: var(--accent-ink);
		font-weight: 600;
	}

	.domain-item .dot {
		width: 8px;
		height: 8px;
		border-radius: 2px;
		transform: rotate(45deg);
		flex: none;
	}

	.domain-item-label {
		flex: 1;
		white-space: nowrap;
	}

	.domain-item-count {
		margin-left: auto;
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
	}

	/* ── Nav search (button + floating popover) ───────────── */
	:global(.navsearch-btn) {
		margin: 0 12px 6px;
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 7px 10px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface-2);
		color: var(--text-3);
		font: inherit;
		font-size: 12.5px;
		cursor: pointer;
		width: calc(100% - 24px);
	}

	:global(.navsearch-btn:hover) {
		border-color: var(--border-strong);
		color: var(--text-2);
	}

	.rail-collapsed :global(.navsearch-btn) {
		justify-content: center;
		padding: 9px 0;
		margin-inline: auto;
		width: 36px;
	}

	:global(.navsearch-pop) {
		z-index: 200;
		min-width: 220px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r);
		box-shadow: var(--sh-2);
		padding: 6px;
	}

	.navsearch-field {
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 4px 6px;
		color: var(--text-3);
		font-size: 12.5px;
	}

	/* Inline search field shown while the rail is open — filters the doctype
	   list in place, no floating popover. */
	.navsearch-inline {
		margin: 0 12px 6px;
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 7px 10px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface-2);
		color: var(--text-3);
	}

	.navsearch-inline:focus-within {
		border-color: var(--border-strong);
	}

	.navsearch-input {
		flex: 1;
		min-width: 0;
		border: none;
		background: none;
		outline: none;
		font: inherit;
		font-size: 12.5px;
		color: var(--text);
	}

	.navsearch-input::placeholder {
		color: var(--text-3);
	}

	.navsearch-results {
		list-style: none;
		margin: 4px 0 0;
		padding: 4px 0 0;
		border-top: 1px solid var(--border);
		max-height: 260px;
		overflow-y: auto;
	}

	.navsearch-results a {
		display: block;
		padding: 6px 8px;
		border-radius: var(--r-sm);
		color: var(--text-2);
		text-decoration: none;
		font-size: 12.5px;
	}

	.navsearch-results a:hover {
		background: var(--sunken);
		color: var(--text);
	}

	.navsearch-empty {
		padding: 6px 8px;
		font-size: 11.5px;
		color: var(--text-3);
	}

	.navsearch-inline-empty {
		padding: 6px 10px;
		font-size: 11.5px;
		color: var(--text-3);
	}

	/* ── Nav ──────────────────────────────────────────────── */
	.nav {
		flex: 1;
		overflow: auto;
		padding: 6px 12px 12px;
	}

	:global(.nav .grp) {
		font-size: 10.5px;
		font-weight: 600;
		letter-spacing: 0.08em;
		text-transform: uppercase;
		color: var(--text-3);
		padding: 13px 10px 6px;
		display: flex;
		align-items: center;
		gap: 6px;
	}

	:global(.nav .grp .gl) {
		width: 5px;
		height: 5px;
		border-radius: 1px;
		transform: rotate(45deg);
		background: var(--text-3);
		opacity: 0.6;
	}

	:global(.nav .nav-btn) {
		display: flex;
		align-items: center;
		gap: 10px;
		width: 100%;
		padding: 7px 10px;
		border-radius: var(--r-sm);
		border: none;
		background: none;
		color: var(--text-2);
		text-decoration: none;
		font: inherit;
		font-size: 13px;
		font-weight: 500;
		position: relative;
		cursor: pointer;
		text-align: left;
	}

	:global(.nav .nav-btn:hover) {
		background: var(--sunken);
		color: var(--text);
	}

	:global(.nav .nav-btn.on) {
		background: var(--accent-weak);
		color: var(--accent-ink);
		font-weight: 600;
	}

	:global(.nav .nav-btn.on::before) {
		content: '';
		position: absolute;
		left: -12px;
		top: 7px;
		bottom: 7px;
		width: 3px;
		border-radius: 0 3px 3px 0;
		background: var(--accent);
	}

	:global(.nav .nav-btn .dt) {
		width: 8px;
		height: 8px;
		border-radius: 2px;
		transform: rotate(45deg);
		flex: none;
	}

	:global(.nav .nav-btn .ic) {
		width: 16px;
		height: 16px;
		flex: none;
		opacity: 0.85;
	}

	:global(.nav .nav-btn .lbl) {
		flex: 1;
		min-width: 0;
		white-space: nowrap;
		overflow: hidden;
		text-overflow: ellipsis;
	}

	:global(.nav .nav-btn .ct) {
		margin-left: auto;
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
		font-weight: 500;
		flex: none;
		transition: margin-right 0.12s;
	}

	/* Make room for the pin icon, which appears on hover. Rows without a pin
	   slot (nested children, search rows) keep their badge steady. */
	:global(.nav .nav-btn.has-pin:hover .ct) {
		margin-right: 17px;
	}

	:global(.nav .nav-btn .pin) {
		color: var(--accent);
		opacity: 0.8;
		flex: none;
	}

	:global(.nav .nav-btn .pin-btn) {
		position: absolute;
		right: 10px;
		top: 50%;
		transform: translateY(-50%);
		background: none;
		border: none;
		padding: 0;
		margin: 0;
		display: flex;
		align-items: center;
		cursor: pointer;
		color: var(--text-3);
		opacity: 0;
		transition: opacity 0.12s;
	}

	:global(.nav .nav-btn:hover .pin-btn) {
		opacity: 1;
	}

	:global(.nav .nav-btn .pin-btn:hover) {
		color: var(--accent);
	}

	:global(.nav .nav-btn .pin-btn .pin-ic) {
		color: inherit;
	}

	/* ── Tree caret + subtree indent ─────────────────────── */
	/* The caret toggles a doctype's composition subtree; childless rows render
	   an invisible spacer so every icon column stays aligned. */
	:global(.nav .nav-btn .tw) {
		flex: none;
		width: 14px;
		height: 14px;
		margin-left: -4px;
		padding: 0;
		border: none;
		background: none;
		display: flex;
		align-items: center;
		justify-content: center;
		border-radius: 3px;
		color: var(--text-3);
		cursor: pointer;
	}

	:global(.nav .nav-btn .tw:hover) {
		color: var(--text);
		background: var(--sunken);
	}

	:global(.nav .nav-btn .tw svg) {
		transition: transform 0.12s;
	}

	:global(.nav .nav-btn .tw.open svg) {
		transform: rotate(90deg);
	}

	:global(.nav .nav-btn .tw-none) {
		visibility: hidden;
	}

	:global(.nav .configrow) {
		margin-top: 6px;
		border-top: 1px solid var(--border);
		padding-top: 8px;
	}

	/* ── Tooltip (collapsed rail doctype labels) ────────────── */
	/* Tooltip content — the shared tooltip shape. */
</style>
