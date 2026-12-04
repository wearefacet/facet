<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Plus } from '@lucide/svelte';
	import { page } from '$app/state';

	import PageHeader from '$lib/components/primitives/surfaces/PageHeader.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import ListView from '$lib/components/primitives/data/ListView.svelte';
	import { setSearchParams } from '$lib/utils/searchParams.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Currencies — the admin surface over `core.Currency`.
	 *
	 * Currencies are ordinary documents, so the page renders the standard
	 * listing stack: the tab-less `ListView` on its grid surface (columns from
	 * the doctype's fallback rule, shared filter toolbar, sorting, infinite
	 * scroll) with the QuickView peek on row open. Create and edit are the
	 * standard document form routes (`/core/Currency/new`, `/{id}/edit`); show
	 * page and peek render through the seeded `core.DocumentView` templates
	 * (`view` / `form` / `quickView`). Every save fans out and marks the
	 * backend currency registry stale, so money validation and the pickers
	 * follow within the normal consistency window.
	 *
	 * The grid is read-only here: the catalogue needs no inline edit, and the
	 * form routes own writes. It orders by name — a catalogue reads best A–Z.
	 * The columns lead with the picker-relevant fields (name, symbol, ticker,
	 * active, favorite), then the remaining currency fields, then the
	 * `created_at` / `updated_at` timestamps. Trash mode falls back to the
	 * table on its own (tombstone rows cannot edit).
	 */

	let { data } = $props();

	const def = $derived(data.def);
	const driver = $derived(data.driver);
	const parentDocId = $derived(data.parentDocTypeId);

	// The create form returns here after saving (`?from=`), so a new currency
	// lands back in Configure instead of the app-domain show page.
	const newHref = $derived(`/core/Currency/new?from=${encodeURIComponent(page.url.pathname)}`);

	// Trash mode — a listing mode, not a saved view: the toggle rides the
	// `?deleted=` URL param (mirroring the live doctype listing page).
	const includeDeleted = $derived(page.url.searchParams.get('deleted') === 'true');

	function setTrashMode(on: boolean): void {
		setSearchParams({ deleted: on ? 'true' : null });
	}
</script>

<svelte:head>
	<title>{m.configure_currencies_page_title()}</title>
</svelte:head>

<div class="page" class:listing={!includeDeleted}>
	<PageHeader title={m.configure_currencies_title()} subtitle={m.configure_currencies_subtitle()}>
		{#snippet actions()}
			<div class="trash-toggle" role="group" aria-label={m.configure_listing_mode_aria()}>
				<button
					class="trash-seg"
					class:seg-on={!includeDeleted}
					aria-pressed={!includeDeleted}
					onclick={() => setTrashMode(false)}>{m.configure_listing_live()}</button
				>
				<button
					class="trash-seg"
					class:seg-on={includeDeleted}
					aria-pressed={includeDeleted}
					onclick={() => setTrashMode(true)}>{m.common_deleted()}</button
				>
			</div>
			<Can doctype="core.Currency" action="create">
				<Button href={newHref} variant="primary" size="sm">
					{#snippet iconLeft()}
						<Plus size={14} strokeWidth={2} aria-hidden="true" />
					{/snippet}
					{m.configure_currencies_new_button()}
				</Button>
			</Can>
		{/snippet}
	</PageHeader>

	<ListView
		{driver}
		doctype={def}
		{parentDocId}
		showTabs={false}
		plainSurface="grid"
		plainGridSort={['name']}
		plainColumns={['name', 'symbol', 'ticker', 'active', 'favorite', 'created_at', 'updated_at']}
		{includeDeleted}
	/>
</div>

<style>
	.page {
		padding: 28px 32px 48px;
		max-width: 1400px;
		margin: 0 auto;
	}

	/* The grid fills the viewport below the header and scrolls its rows inside
	   its own frame, so the page itself never scrolls in live mode. Trash mode
	   keeps the table and its content-height page. */
	.page.listing {
		display: flex;
		flex-direction: column;
		height: 100%;
		box-sizing: border-box;
		overflow: hidden;
	}

	.page.listing :global(.listview) {
		flex: 1;
		min-height: 0;
	}

	.trash-toggle {
		display: inline-flex;
		border: 1px solid var(--border);
		border-radius: var(--r-sm);
		overflow: hidden;
	}

	.trash-seg {
		font-family: var(--font-sans);
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
		background: transparent;
		border: none;
		padding: 5px 12px;
		cursor: pointer;
	}

	.trash-seg:hover {
		background: var(--surface-2);
	}

	.trash-seg.seg-on {
		background: var(--surface-2);
		color: var(--text);
	}
</style>
