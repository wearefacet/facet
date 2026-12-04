<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Trash2 } from '@lucide/svelte';
	import DoctypeLogicTab from './DoctypeLogicTab.svelte';
	import Input from '../../primitives/forms/Input.svelte';
	import Select from '../../primitives/forms/Select.svelte';
	import StringListEditor from '../../primitives/forms/StringListEditor.svelte';
	import {
		cronShapeError,
		hookSourceLabel,
		missingExportError,
		type HookRow
	} from './domainHooks.js';
	import { parseExportedSymbols } from '$lib/doctype/lua-symbols.js';
	import * as m from '$lib/paraglide/messages';

	let {
		rows,
		onadd,
		onremove
	}: {
		/** Working-copy rows of the domain's hooks. Entries are mutated in
		 *  place; add and remove stay with the parent (the working-copy
		 *  contract shared by both editors). */
		rows: HookRow[];
		/** Adds a fresh row in the parent and returns it, so the tab can
		 *  select what it created. */
		onadd: () => HookRow;
		/** Removes the row at `index` in the parent. */
		onremove: (index: number) => void;
	} = $props();

	// Selection by object reference — a renamed id never loses the selection
	// (the same rule the doctype editors' panes follow).
	let selected = $state<HookRow | undefined>(undefined);

	// Keep the selection on a live row: default to the first hook on mount
	// and fall back when the selected row is removed. The write is
	// conditional on the identity check, so the effect terminates.
	$effect(() => {
		if (selected === undefined || !rows.includes(selected)) {
			selected = rows[0];
		}
	});

	// Symbols reflect exactly what the hook script exports on its module
	// table — the same reflection the doctype logic tab shows.
	const symbols = $derived(selected ? parseExportedSymbols(selected.script, undefined) : []);
	const exportWarning = $derived(selected ? missingExportError(selected) : undefined);
	const cronError = $derived(
		selected && selected.kind === 'schedule' ? cronShapeError(selected.schedule) : undefined
	);

	function handleAdd() {
		selected = onadd();
	}
</script>

<div class="hookslayout">
	<aside class="rail">
		<div class="railhead">
			<span class="sh">{m.configure_domains_tab_hooks()}</span>
			<button class="addbtn" onclick={handleAdd}>
				{m.configure_domains_add_hook_button()}
			</button>
		</div>
		<div class="raillist">
			{#each rows as row, idx (row)}
				<div class="hrow" class:on={row === selected}>
					<button class="hrowbtn" onclick={() => (selected = row)}>
						<span class="topline">
							<span class="hid">{row.id || '—'}</span>
							<span class="kind">{row.kind}</span>
						</span>
						{#if row.kind === 'event'}
							<span class="trig">{hookSourceLabel(row)}</span>
							<span class="sub"
								>{row.sourceEvents.length > 0
									? row.sourceEvents.join(', ')
									: m.configure_domains_hook_all_events()}</span
							>
						{:else}
							<span class="trig">{row.schedule || '—'}</span>
						{/if}
					</button>
					<button
						class="del"
						aria-label={m.configure_domains_hook_remove_aria({ id: row.id })}
						onclick={() => onremove(idx)}
					>
						<Trash2 size={13} strokeWidth={1.8} aria-hidden="true" />
					</button>
				</div>
			{:else}
				<div class="empty">{m.configure_domains_hooks_empty()}</div>
			{/each}
		</div>
	</aside>

	<section class="editor">
		{#if selected}
			<p class="hint">{m.configure_domains_hooks_helper()}</p>
			<div class="config">
				<Input
					label={m.configure_domains_hook_id_label()}
					helper={m.configure_domains_hook_id_helper()}
					idScope={selected.id || 'hook'}
					bind:value={selected.id}
				/>
				<Select
					label={m.configure_domains_hook_kind_label()}
					options={[
						{ value: 'event', label: m.configure_domains_hook_kind_event() },
						{ value: 'schedule', label: m.configure_domains_hook_kind_schedule() }
					]}
					value={selected.kind}
					onValueChange={(v) => {
						if (v === 'event' || v === 'schedule') selected!.kind = v;
					}}
				/>
				{#if selected.kind === 'event'}
					<Input
						label={m.configure_domains_hook_source_domain_label()}
						helper={m.configure_domains_hook_source_domain_helper()}
						idScope={selected.id || 'hook'}
						bind:value={selected.sourceDomain}
					/>
					<Input
						label={m.configure_domains_hook_source_doctype_label()}
						helper={m.configure_domains_hook_source_doctype_helper()}
						idScope={selected.id || 'hook'}
						bind:value={selected.sourceDocType}
					/>
					<div class="events">
						<StringListEditor
							label={m.configure_domains_hook_events_label()}
							helper={m.configure_domains_hook_events_helper()}
							mono
							bind:values={selected.sourceEvents}
						/>
					</div>
				{:else}
					<Input
						label={m.configure_domains_hook_schedule_label()}
						helper={m.configure_domains_hook_schedule_helper()}
						error={cronError}
						idScope={selected.id || 'hook'}
						bind:value={selected.schedule}
					/>
				{/if}
			</div>
			{#if exportWarning}
				<p class="warn" role="alert">{exportWarning}</p>
			{/if}
			<div class="script">
				<DoctypeLogicTab
					bind:script={selected.script}
					doctypeLabel={selected.id || 'hook'}
					{symbols}
				/>
			</div>
		{:else}
			<div class="noselection">{m.configure_domains_hooks_empty()}</div>
		{/if}
	</section>
</div>

<style>
	.hookslayout {
		display: grid;
		grid-template-columns: 264px 1fr;
		height: 100%;
		overflow: hidden;
	}

	/* ── Rail ───────────────────────────────────────────────────────────── */
	.rail {
		border-right: 1px solid var(--border);
		background: var(--surface-2);
		display: flex;
		flex-direction: column;
		min-height: 0;
	}
	.railhead {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 8px;
		padding: 14px 16px 10px;
	}
	.railhead .sh {
		font-size: 11px;
		font-weight: 600;
		color: var(--text-3);
		text-transform: uppercase;
		letter-spacing: 0.05em;
	}
	.addbtn {
		font: inherit;
		font-size: 11.5px;
		font-weight: 600;
		color: var(--accent-ink);
		background: var(--accent-weak);
		border: 1px solid transparent;
		border-radius: var(--r);
		padding: 4px 9px;
		cursor: pointer;
		white-space: nowrap;
		transition:
			background 0.12s,
			border-color 0.12s;
	}
	.addbtn:hover {
		border-color: var(--accent);
	}
	.raillist {
		overflow: auto;
		padding: 0 12px 16px;
		display: flex;
		flex-direction: column;
		gap: 6px;
	}
	.hrow {
		display: flex;
		align-items: stretch;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		overflow: hidden;
	}
	.hrow:hover {
		border-color: var(--border-strong);
	}
	.hrow.on {
		background: var(--accent-weak);
		border-color: var(--accent);
	}
	.hrowbtn {
		font: inherit;
		flex: 1;
		min-width: 0;
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		gap: 2px;
		text-align: left;
		background: none;
		border: none;
		padding: 8px 10px;
		cursor: pointer;
		color: inherit;
	}
	.topline {
		display: flex;
		align-items: center;
		gap: 7px;
		width: 100%;
	}
	.hid {
		font-family: var(--font-mono);
		font-size: 12px;
		font-weight: 600;
		color: var(--text);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.kind {
		font-family: var(--font-mono);
		font-size: 9.5px;
		letter-spacing: 0.04em;
		color: var(--text-3);
		background: var(--sunken);
		border-radius: 4px;
		padding: 1px 5px;
		flex: none;
	}
	.trig {
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-2);
		max-width: 100%;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.sub {
		font-size: 10.5px;
		color: var(--text-3);
		max-width: 100%;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.del {
		display: flex;
		align-items: center;
		justify-content: center;
		width: 28px;
		border: none;
		background: none;
		color: var(--text-3);
		cursor: pointer;
		flex: none;
	}
	.del:hover {
		color: var(--danger);
		background: var(--surface-2);
	}
	.empty {
		font-size: 12px;
		color: var(--text-3);
		padding: 12px 4px;
		line-height: 1.5;
	}

	/* ── Editor column ──────────────────────────────────────────────────── */
	.editor {
		display: flex;
		flex-direction: column;
		gap: 12px;
		padding: 16px 20px 16px;
		min-width: 0;
		min-height: 0;
		overflow: hidden;
	}
	.hint {
		font-size: 12px;
		color: var(--text-3);
		line-height: 1.5;
		margin: 0;
	}
	.config {
		display: grid;
		grid-template-columns: repeat(2, minmax(0, 1fr));
		gap: 12px 16px;
	}
	.events {
		grid-column: 1 / -1;
	}
	.warn {
		font-size: 12px;
		color: var(--warn);
		background: var(--warn-weak, rgba(217, 119, 6, 0.12));
		border: 1px solid var(--warn);
		border-radius: var(--r);
		padding: 7px 11px;
		margin: 0;
	}
	.script {
		flex: 1;
		min-height: 0;
	}
	.noselection {
		flex: 1;
		display: flex;
		align-items: center;
		justify-content: center;
		font-size: 12.5px;
		color: var(--text-3);
		border: 1px dashed var(--border);
		border-radius: var(--r);
	}
</style>
