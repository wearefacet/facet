<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import ExportMenu from './ExportMenu.svelte';
	import ImportDialog from './ImportDialog.svelte';
	import type { ViewExportItem } from '$lib/importExport/importExportClient.js';

	/**
	 * ImportExportActions — the table toolbar's import + export affordance
	 * for one doctype: one "Import/Export" menu. The Import item opens the
	 * import dialog, which owns the file pick through the job report; the
	 * export items enqueue immediately. `view` carries the table's current
	 * state for the "Export current view as CSV" export item; `null` (trash mode,
	 * or a surface with no view export) hides it.
	 */
	let {
		domain,
		doctype,
		view = null,
		onimported
	}: {
		domain: string;
		doctype: string;
		view?: ViewExportItem | null;
		/** Forwarded to the import dialog — the host refreshes its list on it. */
		onimported?: () => void;
	} = $props();

	let importOpen = $state(false);

	// Import first, then the separator that splits it from the export group
	// (the separator's label is only the each-loop key — it never renders).
	const menuLeading = [
		{ label: m.impex_import(), onclick: () => (importOpen = true) },
		{ label: '', separator: true }
	];
</script>

<div class="ie-actions">
	<ExportMenu {domain} {doctype} {view} label={m.impex_menu()} leadingItems={menuLeading} />
</div>

<ImportDialog bind:open={importOpen} {domain} {doctype} {onimported} />

<style>
	.ie-actions {
		display: inline-flex;
		align-items: center;
		/* The toolbar row gives the actions no right inset — without this the
		   trigger hugs the edge while the FilterBar's search keeps its 14px. */
		margin-right: 14px;
		margin-left: auto;
	}
</style>
