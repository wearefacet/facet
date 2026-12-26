<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { untrack } from 'svelte';
	import { Dialog } from 'bits-ui';
	import { X, ChevronLeft } from '@lucide/svelte';
	import Select from '$lib/components/primitives/forms/Select.svelte';
	import { parseLevelInput } from '$lib/iam/roleLevel.js';
	import { mergeTemplates, templateDotColor, type TemplateContentLike } from './roleTemplates.js';
	import type { RoleTemplateSource } from '$lib/iam/content.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * NewRoleDialog — the two-step create flow (`doc/frontend/access-roles.md`
	 * → New-role dialog). Step 1 collects name, level, description. Step 2
	 * picks the start: follow role templates (composed — the server merges
	 * their rights), start empty, or copy an existing role (both custom).
	 *
	 * The host resolves `oncreate`; a composed start sends `template_refs`
	 * only, so the backend materializes the rights itself.
	 */

	/** A template row offered in step 2. */
	export interface NewRoleTemplate {
		name: string;
		label: string;
		description?: string;
		source?: RoleTemplateSource | null;
		rightsCount: number;
		/** The template document content the merged preview reads. */
		content: TemplateContentLike;
	}

	/** Where the new role starts — the payload `oncreate` receives. */
	export type NewRoleStart =
		| { mode: 'templates'; refs: string[] }
		| { mode: 'empty' }
		| { mode: 'copy'; sourceRole: string };

	let {
		open = $bindable(false),
		templates = [],
		roles = [],
		onopen,
		oncreate = () => Promise.resolve(null)
	}: {
		open?: boolean;
		/** The templates offered in step 2 (empty hides the composed start). */
		templates?: NewRoleTemplate[];
		/** Existing roles for the copy start (`{name, label}`). */
		roles?: { name: string; label: string }[];
		/**
		 * Called when the dialog opens, so the host can refresh the template
		 * list — a template created after page load must appear in step 2.
		 */
		onopen?: () => void | Promise<void>;
		/**
		 * Called when the user confirms with a non-empty name and a valid
		 * level. Returns `null` on success (the dialog closes), a single
		 * error string (shown as one line), or a `{ message, details }` object
		 * so the structured `DataSourceError.details` array is surfaced with
		 * full context.
		 */
		oncreate?: (
			name: string,
			description: string,
			level: number,
			start: NewRoleStart
		) => Promise<string | { message: string; details: string[] } | null>;
	} = $props();

	let step = $state<1 | 2>(1);
	let name = $state('');
	let description = $state('');
	// Text state for the level field; `parseLevelInput` owns the number.
	let levelInput = $state('');
	// The required hint waits for the first blur, so an untouched dialog does
	// not open with an error. The Create button stays disabled regardless.
	let levelTouched = $state(false);
	let errorMessage = $state<string | undefined>(undefined);
	let errorDetails = $state<string[]>([]);
	let submitting = $state(false);

	// Step 2 state.
	let startMode = $state<'templates' | 'empty' | 'copy'>('empty');
	let pickedTemplates = $state<string[]>([]);
	let copySource = $state('');
	// The copy picker's rows — one option per existing role; `label` is the
	// host's humanized name (the roles list maps through `roleOptions`).
	const copyOptions = $derived(roles.map((r) => ({ value: r.name, label: r.label })));

	function reset() {
		step = 1;
		name = '';
		description = '';
		levelInput = '';
		levelTouched = false;
		errorMessage = undefined;
		errorDetails = [];
		submitting = false;
		startMode = templates.length > 0 ? 'templates' : 'empty';
		pickedTemplates = [];
		copySource = '';
	}

	// Reset whenever the dialog opens, so every open shows a fresh form. A
	// programmatic `open = false` (a successful create, or Cancel) does not fire
	// Bits UI's `onOpenChange`, so a close-time reset would miss those paths and
	// leak the previous entry into the next open.
	//
	// `untrack` keys the effect on `open` alone: `reset()` reads `templates` and
	// `onopen` refreshes that list, so a tracked read would re-run the effect
	// (and wipe the form) on every refresh.
	$effect(() => {
		if (open) {
			untrack(() => {
				reset();
				void onopen?.();
			});
		}
	});

	// iam.Roles.name pattern: ^[a-z][a-z0-9_]*$ — lowercase, starts with a
	// letter, underscores allowed. Validated client-side as a courtesy; the
	// backend re-validates and rejects on conflict (unique).
	const PATTERN = /^[a-z][a-z0-9_]*$/;
	const valid = $derived(PATTERN.test(name.trim()));

	// iam.Roles.level: required integer, 0 through 100.
	const levelValue = $derived(parseLevelInput(levelInput));
	const levelValid = $derived(levelValue !== null);
	const levelError = $derived.by(() => {
		if (levelValid) return undefined;
		if (levelInput.trim() !== '') return m.admin_new_role_level_error();
		return levelTouched ? m.admin_new_role_level_required() : undefined;
	});

	// Step 2 validity: a composed start needs at least one template; a copy
	// start needs a source role.
	const startValid = $derived(
		startMode === 'templates'
			? pickedTemplates.length > 0
			: startMode === 'copy'
				? copySource !== ''
				: true
	);

	// The merged preview of the picked templates — the rights the role will
	// hold once composed (the server applies the same merge).
	const mergedPreview = $derived.by(() => {
		if (startMode !== 'templates' || pickedTemplates.length === 0) return null;
		const docs = pickedTemplates.map(
			(ref) => templates.find((t) => t.name === ref)?.content ?? { permissions: [] }
		);
		const merged = mergeTemplates(docs, pickedTemplates);
		const doctypes = new Set(merged.permissions.map((p) => p.on));
		return { rights: merged.permissions.length, doctypes: doctypes.size };
	});

	function toggleTemplate(name: string) {
		if (pickedTemplates.includes(name)) {
			pickedTemplates = pickedTemplates.filter((n) => n !== name);
		} else {
			pickedTemplates = [...pickedTemplates, name];
		}
	}

	async function handleSubmit() {
		const trimmed = name.trim();
		const level = parseLevelInput(levelInput);
		if (!trimmed || level === null || submitting || step !== 2) return;
		if (!startValid) return;
		submitting = true;
		errorMessage = undefined;
		errorDetails = [];
		const start: NewRoleStart =
			startMode === 'templates'
				? { mode: 'templates', refs: [...pickedTemplates] }
				: startMode === 'copy'
					? { mode: 'copy', sourceRole: copySource }
					: { mode: 'empty' };
		const err = await oncreate(trimmed, description.trim(), level, start);
		submitting = false;
		if (err) {
			if (typeof err === 'string') {
				errorMessage = err;
				errorDetails = [];
			} else {
				errorMessage = err.message;
				errorDetails = err.details;
			}
			return;
		}
		open = false;
	}

	function goNext() {
		if (!valid || !levelValid) return;
		step = 2;
	}

	function goBack() {
		step = 1;
		errorMessage = undefined;
		errorDetails = [];
	}
</script>

<Dialog.Root bind:open>
	<Dialog.Portal>
		<Dialog.Overlay class="new-role-overlay" />
		<Dialog.Content class="new-role-content">
			{#if step === 1}
				<Dialog.Title class="new-role-title">{m.admin_new_role()}</Dialog.Title>
				<Dialog.Description class="new-role-desc">
					{m.admin_new_role_helper()}
				</Dialog.Description>
			{:else}
				<Dialog.Title class="new-role-title">{m.rbac_new_role_start_title()}</Dialog.Title>
				<Dialog.Description class="new-role-desc">
					{m.rbac_new_role_start_desc({ name: name.trim() })}
				</Dialog.Description>
			{/if}

			<form
				class="new-role-form"
				onsubmit={(e) => {
					e.preventDefault();
					if (step === 1) goNext();
					else handleSubmit();
				}}
			>
				{#if step === 1}
					<div class="field">
						<label class="field-label" for="new-role-name">{m.common_name()}</label>
						<input
							id="new-role-name"
							class="name-input"
							class:invalid={name.trim().length > 0 && !valid}
							bind:value={name}
							placeholder={m.admin_new_role_name_placeholder()}
							autocomplete="off"
						/>
						{#if name.trim().length > 0 && !valid}
							<p class="hint">
								{m.admin_new_role_name_error()}
							</p>
						{/if}
					</div>

					<div class="field">
						<label class="field-label" for="new-role-level">{m.admin_new_role_level_label()}</label>
						<input
							id="new-role-level"
							class="level-input"
							class:invalid={levelError !== undefined}
							type="text"
							inputmode="numeric"
							bind:value={levelInput}
							placeholder={m.admin_new_role_level_placeholder()}
							autocomplete="off"
							onblur={() => (levelTouched = true)}
						/>
						{#if levelError}
							<p class="hint hint-error">{levelError}</p>
						{:else}
							<p class="hint">{m.admin_new_role_level_helper()}</p>
						{/if}
					</div>

					<div class="field">
						<label class="field-label" for="new-role-desc">
							{m.common_description()}
							<span class="field-optional">{m.admin_new_role_desc_optional()}</span>
						</label>
						<textarea
							id="new-role-desc"
							class="desc-input"
							bind:value={description}
							placeholder={m.admin_new_role_desc_placeholder()}
							rows="3"></textarea>
					</div>

					<div class="actions">
						<button class="cancel-btn" type="button" onclick={() => (open = false)}
							>{m.common_cancel()}</button
						>
						<button
							class="create-btn"
							type="button"
							disabled={!valid || !levelValid}
							onclick={goNext}
						>
							{m.rbac_new_role_next()}
						</button>
					</div>
				{:else}
					<div class="start-choices">
						{#if templates.length > 0}
							<label class="start-choice">
								<input
									type="radio"
									name="new-role-start"
									value="templates"
									bind:group={startMode}
								/>
								<span>
									<strong>{m.rbac_start_templates()}</strong>
									<span class="start-hint">{m.rbac_start_templates_hint()}</span>
								</span>
							</label>
							{#if startMode === 'templates'}
								<div class="start-detail">
									<div class="tpl-picks">
										{#each templates as t (t.name)}
											<button
												type="button"
												class="tpl-pick"
												class:tpl-pick-on={pickedTemplates.includes(t.name)}
												aria-pressed={pickedTemplates.includes(t.name)}
												onclick={() => toggleTemplate(t.name)}
											>
												<span
													class="tpl-dot"
													style="background: {templateDotColor(t.name)}"
													aria-hidden="true"
												></span>
												{t.label}
												<span class="tpl-pick-rights"
													>{m.rbac_chip_rights({ count: t.rightsCount })}</span
												>
											</button>
										{/each}
									</div>
									{#if mergedPreview}
										<p class="start-preview">
											{m.rbac_start_preview({
												rights: mergedPreview.rights,
												doctypes: mergedPreview.doctypes
											})}
										</p>
									{/if}
								</div>
							{/if}
						{/if}

						<label class="start-choice">
							<input type="radio" name="new-role-start" value="empty" bind:group={startMode} />
							<span>
								<strong>{m.rbac_start_empty()}</strong>
								<span class="start-hint">{m.rbac_start_empty_hint()}</span>
							</span>
						</label>

						{#if roles.length > 0}
							<label class="start-choice">
								<input type="radio" name="new-role-start" value="copy" bind:group={startMode} />
								<span>
									<strong>{m.rbac_start_copy()}</strong>
									<span class="start-hint">{m.rbac_start_copy_hint()}</span>
								</span>
							</label>
							{#if startMode === 'copy'}
								<div class="start-detail">
									<Select
										bind:value={copySource}
										options={copyOptions}
										placeholder={m.rbac_start_copy_placeholder()}
										ariaLabel={m.rbac_start_copy()}
									/>
								</div>
							{/if}
						{/if}
					</div>

					<div class="actions">
						<button class="back-btn" type="button" onclick={goBack}>
							<ChevronLeft size={13} strokeWidth={2} aria-hidden="true" />
							{m.rbac_new_role_back()}
						</button>
						<button class="create-btn" type="submit" disabled={!startValid || submitting}>
							{submitting ? m.common_creating() : m.admin_create_role_button()}
						</button>
					</div>
				{/if}
			</form>

			{#if errorMessage}
				<div class="err" role="alert">
					<p class="err-head">{errorMessage}</p>
					{#if errorDetails.length > 0}
						<ul class="err-details">
							{#each errorDetails as d, index (index)}
								<li>{d}</li>
							{/each}
						</ul>
					{/if}
				</div>
			{/if}

			<Dialog.Close class="close-btn" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.new-role-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(0, 0, 0, 0.45);
		z-index: 100;
	}

	:global(.new-role-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(500px, 90vw);
		max-height: 86vh;
		overflow-y: auto;
		display: flex;
		flex-direction: column;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg, 12px);
		box-shadow: 0 12px 40px rgba(0, 0, 0, 0.25);
		z-index: 101;
		padding: 24px;
		gap: 16px;
	}

	:global(.new-role-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
	}

	:global(.new-role-desc) {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}

	.new-role-form {
		display: flex;
		flex-direction: column;
		gap: 16px;
	}

	.field {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.field-label {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
	}

	.field-optional {
		font-weight: 400;
		color: var(--text-3);
	}

	.name-input,
	.desc-input,
	.level-input {
		width: 100%;
		padding: 9px 11px;
		border: 1px solid var(--border-strong, var(--border));
		border-radius: var(--r);
		background: var(--surface);
		color: var(--text);
		font-size: 13.5px;
		font-family: var(--font-mono);
	}

	.level-input {
		width: 160px;
	}

	.desc-input {
		font-family: var(--font-sans);
		resize: vertical;
		min-height: 64px;
		line-height: 1.45;
	}

	.name-input:focus-visible,
	.desc-input:focus-visible,
	.level-input:focus-visible {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}

	.name-input.invalid,
	.level-input.invalid {
		border-color: var(--danger);
	}

	.hint {
		font-size: 11.5px;
		color: var(--text-3);
		margin: 0;
	}

	.hint-error {
		color: var(--danger);
	}

	/* ── Step 2 ──────────────────────────────────────────────────────────── */
	.start-choices {
		display: flex;
		flex-direction: column;
		gap: 8px;
	}
	.start-choice {
		display: flex;
		align-items: flex-start;
		gap: 9px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		padding: 10px 12px;
		cursor: pointer;
		font-size: 13px;
		color: var(--text);
	}
	.start-choice:has(input:checked) {
		border-color: var(--accent);
		background: color-mix(in srgb, var(--accent-weak) 40%, var(--surface));
	}
	.start-choice input {
		margin-top: 3px;
		accent-color: var(--accent);
	}
	.start-hint {
		display: block;
		font-size: 12px;
		color: var(--text-3);
		margin-top: 2px;
	}
	.start-detail {
		padding: 4px 0 4px 28px;
		display: flex;
		flex-direction: column;
		gap: 8px;
	}
	.tpl-picks {
		display: flex;
		flex-wrap: wrap;
		gap: 6px;
	}
	.tpl-pick {
		display: inline-flex;
		align-items: center;
		gap: 7px;
		border: 1px solid var(--border);
		background: var(--surface);
		border-radius: var(--r-pill, 999px);
		padding: 5px 12px;
		font-size: 12.5px;
		color: var(--text);
		cursor: pointer;
	}
	.tpl-pick-on {
		border-color: var(--accent);
		background: var(--accent-weak);
		color: var(--accent-ink);
		font-weight: 600;
	}
	.tpl-dot {
		width: 8px;
		height: 8px;
		border-radius: 50%;
		flex: none;
	}
	.tpl-pick-rights {
		font-family: var(--font-mono);
		font-size: 10.5px;
		color: var(--text-3);
	}
	.start-preview {
		margin: 0;
		font-size: 12px;
		color: var(--text-2);
	}
	.actions {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
		margin-top: 4px;
	}

	.cancel-btn,
	.create-btn,
	.back-btn {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		padding: 6px 14px;
		border-radius: var(--r);
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}

	.cancel-btn {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		color: var(--text);
	}

	.cancel-btn:hover {
		background: var(--sunken, var(--surface));
	}

	.back-btn {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		color: var(--text);
		margin-right: auto;
	}

	.back-btn:hover {
		background: var(--sunken, var(--surface));
	}

	.create-btn {
		border: 1px solid var(--accent);
		background: var(--accent);
		/* `--on-accent` (dark) sits on the gold fill. `--accent-ink` is gold-on-light
		   and renders near-invisible on a gold fill (see tokens: "Gold fill ≠ gold text"). */
		color: var(--on-accent);
	}

	.create-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}

	.err {
		display: flex;
		flex-direction: column;
		gap: 6px;
		font-size: 13px;
		color: var(--danger);
		margin: 0;
		padding: 8px 10px;
		background: var(--danger-weak, rgba(220, 38, 38, 0.08));
		border-radius: var(--r);
	}

	.err-head {
		margin: 0;
		font-weight: 600;
	}

	.err-details {
		margin: 0;
		padding-left: 16px;
	}

	.err-details li {
		font-family: var(--font-mono);
		font-size: 12px;
		line-height: 1.5;
	}

	:global(.new-role-content .close-btn) {
		position: absolute;
		top: 14px;
		right: 14px;
		width: 28px;
		height: 28px;
		display: grid;
		place-items: center;
		border: none;
		border-radius: var(--r);
		background: none;
		color: var(--text-3);
		cursor: pointer;
	}

	:global(.new-role-content .close-btn:hover) {
		background: var(--sunken);
		color: var(--text);
	}

	:global(.new-role-content .close-btn:focus-visible) {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}
</style>
