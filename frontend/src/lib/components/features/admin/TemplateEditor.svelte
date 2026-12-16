<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import Button from '../../primitives/actions/Button.svelte';
	import { errorMessage } from '$lib/datasource/bannerError.js';
	import { Trash2 } from '@lucide/svelte';

	import RbacMatrix from './RbacMatrix.svelte';
	import {
		buildTree,
		loadState,
		serializeState,
		emptyRow,
		type TemplateListItem,
		type EditorState,
		type ScopeValue,
		type PermissionRaw
	} from './rbacModel.js';
	import {
		normalizeVisibleTags,
		tagMapsEqual,
		visibleTagsPatch,
		type VisibleTagsMap,
		type VisibleTagsPatch
	} from '$lib/iam/roleTags.js';
	import { setUnsavedEditsGate, clearUnsavedEditsGate } from '$lib/unsavedEdits.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Deep clone of plain JSON editor content. `structuredClone` throws a
	 * DataCloneError when the value holds a Svelte 5 `$state` proxy;
	 * `$state.snapshot` unwraps proxies and copies the plain data
	 * underneath, which is all the editor content is.
	 */
	function deepClone<T>(value: T): T {
		return $state.snapshot(value) as T;
	}

	/**
	 * TemplateEditor — the editor behind `/Configure/access/templates`.
	 *
	 * The grants matrix in template mode (`RbacEditor` with
	 * `mode="template"` in the plan): the same per-doctype surface, minus
	 * everything a role has that a template must not — level,
	 * connectivity, budget, members. The template's `label` and its
	 * required `description` (the concern and its justification) are the
	 * host-owned fields; the matrix edits `permissions` and
	 * `visible_tags`.
	 *
	 * The host owns persistence: `onsave` receives the full content
	 * payload; `ondelete` deletes the template (the host resolves the
	 * in-use flow first).
	 */

	type TemplateItem = TemplateListItem;

	let {
		registry,
		domains = [],
		template = null,
		onsave,
		ondelete,
		busy = false
	}: {
		registry: Map<string, Record<string, unknown>>;
		domains?: { id: string; data: Record<string, unknown> }[];
		/** The selected template list item, or null when nothing is selected. */
		template?: TemplateItem | null;
		/** Persist the template content (label, description, permissions,
		 * visible_tags). Reject to surface a save error. Return `false` when
		 * the write is deferred to a host-owned async flow (the impact
		 * dialog): the editor stays dirty and does not resync. */
		onsave?: (
			templateName: string,
			payload: {
				label: string;
				description: string;
				permissions: ReturnType<typeof serializeState>;
				/** A merge patch — a removed tag entry travels as an explicit `null`. */
				visible_tags: VisibleTagsPatch;
			}
		) => Promise<boolean | void>;
		/** Delete the named template. The host owns the in-use resolution. */
		ondelete?: (templateName: string) => Promise<void>;
		busy?: boolean;
	} = $props();

	// ── Tree build (same as RbacEditor) ───────────────────────────────────
	const tree = $derived.by(() => {
		const built = buildTree(registry);
		if (domains.length === 0) return built;
		const byId = new Map(domains.map((d) => [d.id, d.data]));
		return built.map((d) => {
			const data = byId.get(d.domain) ?? {};
			return {
				...d,
				color: typeof data.color === 'string' ? data.color : undefined,
				description: typeof data.description === 'string' ? data.description : undefined
			};
		});
	});

	const templateName = $derived(template?.data.name ?? '');

	// ── Host-owned fields (label + description) ───────────────────────────
	let label = $state('');
	let description = $state('');
	let committedLabel = $state('');
	let committedDescription = $state('');

	// ── Rights state ──────────────────────────────────────────────────────
	let editorState = $state<EditorState>({});
	let workingTags = $state<VisibleTagsMap>(normalizeVisibleTags(null));
	let committedState = $state<EditorState>({});
	let committedTags = $state<VisibleTagsMap>(normalizeVisibleTags(null));
	let committedName = $state('');

	const loadedState = $derived.by<EditorState>(() => {
		if (!template) return {};
		return loadState({ permissions: (template.data.permissions ?? []) as PermissionRaw[] });
	});

	const serialized = $derived(serializeState(editorState));

	const labelDirty = $derived(label !== committedLabel);
	const descriptionDirty = $derived(description !== committedDescription);
	const stateDirty = $derived(
		JSON.stringify(serialized) !== JSON.stringify(serializeState(committedState))
	);
	const tagsDirty = $derived(!tagMapsEqual(workingTags, committedTags));
	const dirty = $derived(labelDirty || descriptionDirty || stateDirty || tagsDirty);

	// Resync when the selected template changes (or its content reloads).
	$effect(() => {
		const name = templateName;
		if (committedName !== name) {
			committedName = name;
			label = template?.data.label ?? '';
			description = template?.data.description ?? '';
			committedLabel = label;
			committedDescription = description;
			committedState = deepClone(loadedState);
			committedTags = deepClone(normalizeVisibleTags(template?.data.visible_tags));
			editorState = deepClone(committedState);
			workingTags = deepClone(committedTags);
		}
	});

	/** Re-baseline from the (just refreshed) template after a save. */
	function resync() {
		label = template?.data.label ?? '';
		description = template?.data.description ?? '';
		committedLabel = label;
		committedDescription = description;
		committedState = deepClone(loadedState);
		committedTags = deepClone(normalizeVisibleTags(template?.data.visible_tags));
		editorState = deepClone(committedState);
		workingTags = deepClone(committedTags);
	}

	// ── Matrix write handlers ─────────────────────────────────────────────
	function setScope(qualified: string, action: string, value: ScopeValue[]) {
		const current = editorState[qualified] ?? emptyRow();
		editorState = {
			...editorState,
			[qualified]: { ...current, [action]: value }
		};
	}

	function setBaselineTags(tags: string[]) {
		const next: VisibleTagsMap = { ...workingTags };
		if (tags.length === 0) delete next['*.*'];
		else next['*.*'] = [...tags];
		workingTags = next;
	}

	function setDoctypeTags(qualified: string, tags: string[]) {
		const next: VisibleTagsMap = { ...workingTags };
		if (tags.length === 0) delete next[qualified];
		else next[qualified] = [...tags];
		workingTags = next;
	}

	// ── Save / discard / delete ───────────────────────────────────────────
	let saving = $state(false);
	let saveError = $state<string | undefined>(undefined);

	const effectiveBusy = $derived(busy || saving);

	async function save() {
		if (!templateName || effectiveBusy || !onsave) return;
		saving = true;
		saveError = undefined;
		try {
			const outcome = await onsave(templateName, {
				label: label.trim(),
				description: description.trim(),
				permissions: serialized,
				visible_tags: visibleTagsPatch(workingTags, committedTags)
			});
			// `false` = the host deferred the write (impact dialog); keep the
			// working copy dirty until that flow resolves.
			if (outcome !== false) resync();
		} catch (err) {
			saveError = errorMessage(err);
		} finally {
			saving = false;
		}
	}

	async function discard() {
		if (!dirty) return;
		resync();
		saveError = undefined;
	}

	const unsavedGate = () => dirty;
	$effect(() => {
		setUnsavedEditsGate(unsavedGate);
		return () => clearUnsavedEditsGate(unsavedGate);
	});

	async function handleDelete() {
		if (!templateName || effectiveBusy || !ondelete) return;
		saveError = undefined;
		try {
			await ondelete(templateName);
		} catch (err) {
			saveError = errorMessage(err);
		}
	}

	const descriptionValid = $derived(description.trim().length > 0);
</script>

<div class="tpl-editor">
	{#if !template}
		<p class="tpl-empty">{m.rbac_template_pick()}</p>
	{:else}
		<header class="tpl-head">
			<div class="tpl-title-row">
				<div class="tpl-name-block">
					<label class="tpl-label-field">
						<span class="tpl-field-label">{m.rbac_template_label()}</span>
						<input
							type="text"
							class="tpl-label-input"
							bind:value={label}
							disabled={effectiveBusy}
						/>
					</label>
					<span class="tpl-name-mono" title={m.rbac_template_name_title()}>{templateName}</span>
					{#if template.data.source?.package}
						<span class="tpl-source" title={m.rbac_template_source_title()}>
							{template.data.source.package}
						</span>
					{/if}
				</div>
				<div class="tpl-actions">
					<Button
						variant="danger"
						size="sm"
						onclick={handleDelete}
						disabled={effectiveBusy || !ondelete}
					>
						{#snippet iconLeft()}<Trash2 size={14} stroke-width={2} />{/snippet}
						{m.common_delete()}
					</Button>
					<Button variant="ghost" size="sm" onclick={discard} disabled={!dirty || effectiveBusy}>
						{m.admin_discard_button()}
					</Button>
					<Button
						variant="primary"
						size="sm"
						onclick={save}
						disabled={!dirty || effectiveBusy || !descriptionValid}
						loading={saving}
						title={descriptionValid ? undefined : m.rbac_template_desc_required_error()}
					>
						{saving ? m.common_saving() : m.common_save()}
					</Button>
				</div>
			</div>
			{#if saveError}
				<p class="tpl-save-error" role="alert">{saveError}</p>
			{/if}
			<label class="tpl-desc-field">
				<span class="tpl-field-label">
					{m.common_description()}
					<span class="tpl-field-req">{m.rbac_template_desc_required_hint()}</span>
				</span>
				<textarea
					class="tpl-desc-input"
					bind:value={description}
					rows="2"
					placeholder={m.rbac_new_template_desc_placeholder()}
					disabled={effectiveBusy}></textarea>
			</label>
		</header>

		{#if tree.length === 0}
			<p class="tpl-empty">{m.admin_no_doctypes()}</p>
		{:else}
			<RbacMatrix
				{tree}
				grants={editorState}
				visibleTags={workingTags}
				tagsEditable={true}
				showOrigins={false}
				onSet={setScope}
				onSetBaselineTags={setBaselineTags}
				onSetDoctypeTags={setDoctypeTags}
				resetKey={templateName}
			/>
		{/if}
	{/if}
</div>

<style>
	.tpl-editor {
		display: flex;
		flex-direction: column;
		gap: 16px;
	}
	.tpl-empty {
		font-size: 13px;
		color: var(--text-3);
		padding: 24px 0;
	}
	.tpl-head {
		display: flex;
		flex-direction: column;
		gap: 12px;
	}
	.tpl-title-row {
		display: flex;
		flex-wrap: wrap;
		align-items: flex-end;
		gap: 12px;
	}
	.tpl-name-block {
		display: flex;
		flex-direction: column;
		gap: 4px;
		flex: 1 1 280px;
		min-width: 0;
	}
	.tpl-field-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
	}
	.tpl-label-input {
		width: 100%;
		max-width: 360px;
		padding: 8px 11px;
		border: 1px solid var(--border-strong, var(--border));
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-size: 14px;
		font-weight: 600;
	}
	.tpl-label-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}
	.tpl-name-mono {
		font-family: var(--font-mono);
		font-size: 11.5px;
		color: var(--text-3);
	}
	.tpl-source {
		align-self: flex-start;
		font-size: 11px;
		font-weight: 600;
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
		border-radius: var(--r-pill, 999px);
		padding: 2px 9px;
	}
	.tpl-actions {
		display: flex;
		align-items: center;
		gap: 8px;
		margin-left: auto;
	}
	.tpl-save-error {
		margin: 0;
		font-size: 13px;
		color: var(--danger);
	}
	.tpl-desc-field {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}
	.tpl-field-req {
		font-weight: 400;
		color: var(--text-3);
	}
	.tpl-desc-input {
		width: 100%;
		padding: 9px 11px;
		border: 1px solid var(--border-strong, var(--border));
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-family: var(--font-sans);
		font-size: 13px;
		line-height: 1.5;
		resize: vertical;
	}
	.tpl-desc-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}
</style>
