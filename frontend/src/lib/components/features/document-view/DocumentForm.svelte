<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import { onNavigate } from '$app/navigation';
	import { Save, TriangleAlert } from '@lucide/svelte';
	import DocumentViewTemplate from '$lib/components/features/document-view/DocumentViewTemplate.svelte';
	import DvtRelation from '$lib/components/features/document-view/DvtRelation.svelte';
	import DvtInputSecret from '$lib/components/features/document-view/DvtInputSecret.svelte';
	import DvtInputFile from '$lib/components/features/document-view/DvtInputFile.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Input from '$lib/components/primitives/forms/Input.svelte';
	import Select from '$lib/components/primitives/forms/Select.svelte';
	import Toggle from '$lib/components/primitives/forms/Toggle.svelte';
	import DurationInput from '$lib/components/primitives/forms/DurationInput.svelte';
	import DatetimePicker from '$lib/components/primitives/forms/DatetimePicker.svelte';
	import PeriodPicker from '$lib/components/primitives/forms/PeriodPicker.svelte';
	import MoneyInput from '$lib/components/primitives/forms/MoneyInput.svelte';
	import ColorInput from '$lib/components/primitives/forms/ColorInput.svelte';
	import StructuredInput from '$lib/components/primitives/forms/StructuredInput.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import DoctypeHeader from '$lib/components/primitives/content/DoctypeHeader.svelte';
	import ReferencePicker from '$lib/components/primitives/forms/ReferencePicker.svelte';
	import ReferenceListEditor from '$lib/components/primitives/forms/ReferenceListEditor.svelte';
	import {
		buildFormCreate,
		buildFormPatch,
		coerceBag,
		filterFormValues,
		templateInputFields
	} from '$lib/doctype/formDiff.js';
	import { ensureAbsoluteUrl, urlAdornment, urlFieldError } from '$lib/doctype/urlValue.js';
	import { seedCreateValues, seedEditValues } from '$lib/doctype/formSeed.js';
	import { groupFieldErrors } from '$lib/doctype/fieldErrors.js';
	import type { FieldErrorMap } from '$lib/doctype/fieldErrors.js';
	import { splitQualifiedRef } from '$lib/datasource/qualifiedRef.js';
	import { resolveParentRel } from '$lib/doctype/parentLink.js';
	import { DataSourceError } from '$lib/datasource/types';
	import { toBannerError, errorMessage } from '$lib/datasource/bannerError.js';
	import type { DocumentResponse, ValidationError } from '$lib/datasource/types';
	import type {
		TemplateNode,
		InputSecretNode,
		InputFileNode,
		RelationNode
	} from '$lib/template-types';
	import type { FieldDef, DoctypeDef, MoneyValue, PeriodValue } from '$lib/doctype/types.js';
	import { humanize, parseDoctypeDef } from '$lib/doctype/types.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import { DoctypeRegistry } from '$lib/datasource/DoctypeRegistry.js';
	import { computeChildOps, type ChildSaveOutcome } from '$lib/doctype/childDrafts.js';
	import { buildFallbackChildRelations } from './fallbackChildRelations.js';
	import { registerRouteShortcuts } from '$lib/shortcuts.svelte';
	import { fieldVisible } from '$lib/permissions.svelte';
	import { confirm } from '$lib/confirm.svelte';
	import { toast } from '$lib/toast.svelte';
	import {
		clearUnsavedEditsGate,
		setUnsavedEditsGate,
		hasUnsavedEdits
	} from '$lib/unsavedEdits.js';
	import type { FieldStageRegistrar } from './fieldStage.js';

	/**
	 * Create/Edit document form surface.
	 *
	 * Both the `/{domain}/{doctype}/new` and `.../{id}/edit` routes render a
	 * form driven by the doctype's `kind: form` DocumentView template (falling
	 * back to one input per scalar field when no template exists). The only
	 * differences between the two modes are how the values bag is seeded and
	 * which mutation is issued on save — this component owns the rest.
	 *
	 * **Saving is explicit (Option A of QB-2026-11-30-06).** There is no
	 * autosave: the Save button, `Mod+S` and `Mod+Enter` are the only writes.
	 * Because the edits sit in the local bag until then, the form makes the
	 * unsaved state loud — a dirty marker on the header title, a line under
	 * the header naming the way out, a guarded Back/Cancel, a guard on every
	 * in-app navigation (any link, the sidebar, the browser Back button) and
	 * the shared `beforeunload` gate for a tab close or a reload. Leaving
	 * discards the edits only after the user confirms.
	 */

	let {
		mode,
		def,
		view,
		driver,
		document
	}: {
		mode: 'create' | 'edit';
		/** Doctype definition — drives the fallback form and field typing. */
		def: DoctypeDef;
		/** Resolved `kind: form` view (template may be null → fallback form). */
		view: { kind: string; template: TemplateNode | null };
		driver: DataDriver;
		/** Persisted document — required in `edit` mode, ignored in `create`. */
		document?: DocumentResponse<Record<string, unknown>>;
	} = $props();

	const doc = $derived((document ?? null) as DocumentResponse<Record<string, unknown>> | null);

	/** The created document, kept in the bag after a successful create. */
	let createdDoc = $state<DocumentResponse<Record<string, unknown>> | null>(null);

	/**
	 * The document this form edits. A create form holds `createdDoc` from the
	 * first save onward, so the DVT nodes below read the stored values — the
	 * same render an edit form gets from its `document` prop.
	 */
	const formDoc = $derived(doc ?? createdDoc);

	/**
	 * Return path carried by the `?from=` query param — set by the surfaces
	 * that open the form from another route (the QuickView peek's edit
	 * pencil, a configure listing's New button). After a successful save the
	 * form navigates there instead of the show page, so a currency edited
	 * from `/Configure/currencies` lands back in Configure rather than in
	 * the app domain. Same-origin absolute paths only (an open-redirect
	 * guard: `//host` and scheme-relative forms are rejected).
	 */
	const returnHref = $derived.by<string | null>(() => {
		const raw = page.url.searchParams.get('from');
		if (!raw || !raw.startsWith('/') || raw.startsWith('//')) return null;
		return raw;
	});

	const listHref = $derived(
		`/${encodeURIComponent(def.domain)}/${encodeURIComponent(def.doctype)}`
	);
	const showHref = $derived(
		doc
			? `/${encodeURIComponent(def.domain)}/${encodeURIComponent(def.doctype)}/${encodeURIComponent(doc.meta.id)}`
			: listHref
	);
	const backHref = $derived(returnHref ?? (mode === 'edit' ? showHref : listHref));
	const headerTitle = $derived(
		mode === 'edit'
			? m.doc_edit_title({ name: doc?.meta.display_name ?? doc?.meta.id ?? '' })
			: m.doc_new_title({ doctype: def.doctype })
	);

	// Editable values bag — seeded from field defaults on create, or (on edit)
	// the persisted content over neutral per-type seeds for keys it does not
	// contain. Input nodes bind to this object; on save it is coerced and
	// POSTed/PATCHed as the content.
	// svelte-ignore state_referenced_locally — intentional snapshot: a form owns
	// the values it loaded (later `document` changes must not clobber user
	// edits), and this component is remounted per SvelteKit route.
	const values = $state<Record<string, unknown>>(
		mode === 'edit' ? seedEditValues(def, doc?.data) : seedCreateValues(def)
	);

	// In a create form the baseline below starts empty and follows the saved
	// document once the first create lands — see `persistedIdentity`.

	// Synthetic empty document for `create`: `DocumentViewTemplate` requires a
	// `document` prop (display nodes read `document.data[...]`). Input nodes
	// bind to `values`, so the empty data bag does not affect editing.
	// `$derived` keeps the meta columns in sync if the definition is replaced.
	const emptyDoc = $derived({
		data: {},
		meta: {
			id: '',
			mid: '',
			domain: def.domain,
			doc_type: def.doctype,
			version: 0,
			schema_version: def.schema_version ?? 1,
			display_name: null,
			created_at: '',
			updated_at: ''
		}
	} as DocumentResponse<Record<string, unknown>>);

	// ── Composition parent (create mode on a `member_of` child) ───────────
	//
	// A composition child is created through the parent's nested route
	// (`doc(parentId).children(rel)`) — the backend stamps the system-managed
	// `meta.parent_id` and rejects the flat create with a 422. When the child
	// doctype is `nav_visible`, its listing page links here, so the form owns
	// a required parent picker and routes the save through the nested route.
	// `?parent=<id>` (bare id or qualified ref) preselects the picker for a
	// deep link from a parent surface.
	const parentQualified = $derived(def.member_of ? `${def.domain}.${def.member_of}` : null);
	const isChildCreate = $derived(mode === 'create' && parentQualified !== null);

	// svelte-ignore state_referenced_locally — intentional snapshot: the picker
	// seeds once from the `?parent=` deep link (the form is remounted per
	// SvelteKit route, same contract as the `values` bag above).
	let parentValue = $state(
		mode === 'create' && def.member_of ? seedParentValue(def.domain, def.member_of) : ''
	);
	/** Relation key on the parent whose target is this child doctype. */
	let parentRel = $state<string | null>(null);
	let parentDefState = $state<'loading' | 'ready' | 'missing'>('loading');
	/** Save-gate error — set when the user submits without a usable parent. */
	let parentGateError = $state<string | null>(null);
	let parentRelSeq = 0;

	function seedParentValue(domain: string, memberOf: string): string {
		const raw = page.url.searchParams.get('parent');
		if (!raw) return '';
		const parts = splitQualifiedRef(raw);
		return parts ? `${parts.domain}.${parts.doctype}.${parts.id}` : `${domain}.${memberOf}.${raw}`;
	}

	async function loadParentRawDef(qualified: string): Promise<Record<string, unknown> | undefined> {
		const local = driver.getDoctypeDefinition(qualified);
		if (local) return local;
		const reg = await DoctypeRegistry.cached(driver);
		return reg.doctypeDefinitions.get(qualified);
	}

	$effect(() => {
		if (!isChildCreate || !parentQualified) return;
		const my = ++parentRelSeq;
		parentDefState = 'loading';
		void (async () => {
			const raw = await loadParentRawDef(parentQualified);
			if (my !== parentRelSeq) return;
			if (!raw) {
				parentRel = null;
				parentDefState = 'missing';
				return;
			}
			parentRel = resolveParentRel(raw, def.doctype);
			parentDefState = 'ready';
		})();
	});

	// Pick a parent again → the stale save-gate error no longer applies.
	$effect(() => {
		if (parentValue && parentGateError) parentGateError = null;
	});

	/** Picker error: the save gate first, then the structural link breaks. */
	const parentPickerError = $derived.by<string | undefined>(() => {
		if (parentGateError) return parentGateError;
		if (parentDefState === 'missing') {
			return m.doc_form_parent_missing({ doctype: def.member_of ?? '' });
		}
		if (parentDefState === 'ready' && !parentRel) {
			return m.doc_form_parent_broken({ doctype: def.member_of ?? '' });
		}
		return undefined;
	});

	// Fallback form: when no `kind: form` DocumentView exists, render one input
	// per editable field straight from the doctype definition. Read-only fields
	// cannot be sent in the patch (backend 422) and are skipped. Fields the
	// caller cannot see are skipped too (B-176): the presented definition
	// carries every declared field, but the write guard refuses invisible-field
	// writes with 403 — offering the input (the secret "Set value" affordance
	// included) invites an action the caller can never take. The show page
	// renders only stored fields, which the read mask already filtered.
	// Secret fields render through `DvtInputSecret` (B-129) — the same stage/adopt
	// affordance the template form's `input-secret` node uses — so the persisted
	// `{mode, version, set_at}` marker never binds into a plain text input.
	// Structured fields (object / array / dictionary) edit as schema-checked
	// JSON through `StructuredInput` (B-105): the object/array pair rendered
	// no widget at all before, and the dictionary one submitted raw text the
	// backend always rejected.
	const fallbackFields = $derived.by<FieldDef[]>(() =>
		def.fields.filter(
			(f) =>
				f.type !== 'data' &&
				!f.read_only &&
				!f.replicate &&
				fieldVisible(f, `${def.domain}.${def.doctype}`)
		)
	);

	/** Build the `input-secret` node the fallback form feeds to `DvtInputSecret`. */
	function secretNode(field: FieldDef): InputSecretNode {
		return {
			type: 'input-secret',
			field: field.key,
			label: field.title ?? humanize(field.key),
			required: field.required
		};
	}

	/** Build the `input-file` node the fallback form feeds to `DvtInputFile` —
	 *  the same uploader the DVT path renders, so a `file` field never falls
	 *  back to a raw textbox holding the artifact id. */
	function fileNode(field: FieldDef): InputFileNode {
		return {
			type: 'input-file',
			field: field.key,
			label: field.title ?? humanize(field.key),
			required: field.required
		};
	}

	/** Qualified target doctype of a single-value reference field — bare names
	 *  qualify against the field's own domain, the same contract as
	 *  `DvtInputReference` (the picker needs the canonical `{domain}.{Doctype}`
	 *  form for its forced mode). */
	function refTargetDoctype(field: FieldDef): string | undefined {
		if (!field.doctype) return undefined;
		return field.doctype.includes('.') ? field.doctype : `${def.domain}.${field.doctype}`;
	}

	let saving = $state(false);
	let errorMsg = $state<string | null>(null);
	let fieldErrors = $state<FieldErrorMap>({});
	let generalErrors = $state<ValidationError[]>([]);

	// ── In-flight field stages (B-191) ──────────────────────────────────
	//
	// An async field widget (the secret input today) registers each stage
	// attempt here: one entry per field, the latest attempt replaces the
	// previous one. The handle reaches the shared values bag only when the
	// stage round-trip resolves, so handleSave awaits every entry before it
	// diffs — sending earlier would silently keep the stored value and look
	// like a successful save.
	//
	// A settled stage leaves the map on success. A failed one stays: its
	// rejection re-surfaces on every later save attempt until the field's
	// next attempt (a re-stage, or a clear, which registers a resolved
	// stage) supersedes it. Saving over a failed stage would drop the typed
	// plaintext without any handle to adopt.
	const pendingFieldStages = new Map<string, Promise<void>>();

	/** The banner text to show if a field's latest stage rejects. */
	const pendingFieldStageLabels = new Map<string, string>();

	const registerFieldStage: FieldStageRegistrar = (field, stage, failureLabel) => {
		pendingFieldStages.set(field, stage);
		if (failureLabel) pendingFieldStageLabels.set(field, failureLabel);
		else pendingFieldStageLabels.delete(field);
		stage.then(
			() => {
				if (pendingFieldStages.get(field) === stage) {
					pendingFieldStages.delete(field);
					pendingFieldStageLabels.delete(field);
				}
			},
			() => {
				// Keep: the failed stage blocks the next save until superseded.
				// This handler also marks the rejection consumed, so a stage that
				// fails without a save never surfaces as an unhandled rejection.
			}
		);
	};

	// Parse validity of the fallback form's structured fields, reported by
	// each StructuredInput (B-118). A key present here marks text the widget
	// cannot parse — invalid JSON or a schema mismatch. In that state the
	// values bag still holds the last valid structure (or the cleared
	// sentinel), so a save would silently send stale content or drop the
	// field; handleSave gates on this map (the ActionArgsDialog pattern:
	// client-side checks block the submit, the backend 422 stays the final
	// guard).
	let structuredInvalid = $state<Record<string, boolean>>({});

	function setStructuredValidity(key: string, ok: boolean): void {
		if (ok) delete structuredInvalid[key];
		else structuredInvalid[key] = true;
	}

	// Parse validity of the form's color fields, reported by each ColorInput
	// (F02-N1, the B-118 pattern). A key present here marks typed text the
	// widget cannot parse — the bag still holds the last valid color, so a
	// save would silently send stale content; handleSave gates on this map
	// like the structured one.
	let colorInvalid = $state<Record<string, boolean>>({});

	function setColorValidity(key: string, ok: boolean): void {
		if (ok) delete colorInvalid[key];
		else colorInvalid[key] = true;
	}

	// ── Unsaved-changes gate (QB-2026-11-30-06, Option A) ─────────────────
	//
	// The form writes only on an explicit save. Until then every edit lives in
	// `values`, so a departure would drop it silently. The gate below drives
	// four signals: the header marker, the header hint, the in-app navigation
	// guard, and the shared `beforeunload` handler (`unsavedEdits.ts`).
	//
	// `persisted` is the baseline the save diffs against. In edit mode it is
	// the loaded content; in create mode it is the seeded bag with field
	// defaults applied. Either way it is coerced through the same rules the
	// diff applies, so an untouched form — defaults included — diffs empty and
	// never fires the gate (UIX-01). `handleSave` advances it after a successful
	// write.

	/** The synthetic key the form stages editable-relation drafts under — never
	 * a real content field, so the dirty diff drops it. */
	const DRAFTS_KEY = '__relation_drafts__';

	/** The synthetic key carrying the picked composition parent on create — a
	 * routing concern, not content, so the dirty diff drops it too. */
	const PARENT_KEY = '__parent';

	// svelte-ignore state_referenced_locally — intentional snapshot: the baseline
	// pairs with the `values` bag above (a form owns the document it loaded).
	let persisted = $state<Record<string, unknown>>(
		doc ? coerceBag(seedEditValues(def, doc.data), def) : coerceBag(seedCreateValues(def), def)
	);

	/** The `id:version` identity of the document `persisted` was seeded from. */
	// svelte-ignore state_referenced_locally — intentional snapshot, paired with
	// the `persisted` baseline above: the effect below compares against it.
	let persistedIdentity = doc ? `${doc.meta.id}:${doc.meta.version}` : '';

	// Re-seed the baseline when the edited document changes identity (a route
	// navigation, or the show page's live refresh landing a new version). The
	// edit route remounts the form on a new id, but a route can reuse the
	// component (e.g. the `/new` and `/[id]` pages sharing one `[doctype]`
	// layout), and a show page can re-run its load under an edit form.
	$effect(() => {
		if (!doc) return;
		const identity = `${doc.meta.id}:${doc.meta.version}`;
		if (identity === persistedIdentity) return;
		persistedIdentity = identity;
		persisted = coerceBag(seedEditValues(def, doc.data), def);
	});

	/** The bag minus the synthetic keys, plus the picked parent. */
	const liveValues = $derived.by<Record<string, unknown>>(() => {
		const bag: Record<string, unknown> = { ...values };
		delete bag[DRAFTS_KEY];
		if (isChildCreate) bag[PARENT_KEY] = parentValue;
		return bag;
	});

	const dirty = $derived.by(() => {
		const bag: Record<string, unknown> = { ...liveValues };
		delete bag[PARENT_KEY];
		return Object.keys(buildFormPatch(bag, def, persisted)).length > 0;
	});
	const unsavedGate = () => dirty;

	// Read-only hooks for the component tests (stories mount this component
	// directly): they observe the two signals the gate is built from. Svelte 5
	// exposes only exported instance bindings through `mount`.
	export function unsavedGateState() {
		return { dirty, persisted };
	}

	// Registering from the component body (not an `$effect`) keeps the gate
	// inert during server rendering; the module's identity check makes the
	// cleanup harmless on the server.
	setUnsavedEditsGate(unsavedGate);
	$effect(() => () => clearUnsavedEditsGate(unsavedGate));

	let leaving = false;

	/** Ask before a departure that drops the edits. `null` means the user
	 * answered; `false` means they stayed. The cancel path always lands on
	 * the same question — a `?from=` return would otherwise leave them in
	 * the form with no way to discard. */
	async function confirmLeave(): Promise<boolean> {
		const ok = await confirm({
			title: m.doc_form_unsaved_title(),
			message: m.doc_form_unsaved_leave(),
			confirmLabel: m.admin_discard_button(),
			cancelLabel: m.common_cancel(),
			variant: 'danger'
		});
		if (ok) leaving = true;
		return ok;
	}

	/**
	 * Navigation guard for one departure — the route guard (`onNavigate`) and
	 * the guarded Back/Cancel handler both call it. It confirms, then reports
	 * whether the departure may proceed.
	 */
	async function guardNavigation(): Promise<boolean> {
		if (!hasUnsavedEdits()) return true;
		if (await confirmLeave()) return true;
		toast({ message: m.doc_form_unsaved_blocked() });
		return false;
	}

	/** Back/Cancel handler — confirms, then hands the click to the anchor. */
	async function onBackClick(event: MouseEvent | KeyboardEvent): Promise<void> {
		if (!(event instanceof MouseEvent)) return;
		if (!dirty || leaving) return;
		// Modified clicks (new tab, new window) never drop the current view.
		if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)
			return;
		// Preventing the default stops the anchor's client-side navigation, so
		// `onNavigate` never sees this click — one prompt, not two.
		event.preventDefault();
		if (!(await confirmLeave())) {
			toast({ message: m.doc_form_unsaved_blocked() });
			return;
		}
		// `replaceState` — the abandoned form must not stay in history.
		// eslint-disable-next-line svelte/no-navigation-without-resolve -- backHref is a built pathname (a `?from=` return or the show/list route), not a route id.
		await goto(backHref, { replaceState: true });
	}

	// Every other in-app departure — any link in the shell, the sidebar, the
	// command palette, the browser Back button — passes here before it starts.
	// SvelteKit can only cancel a navigation inside `onNavigate`, so a refused
	// departure is re-issued after the confirmation. A successful save clears
	// the gate, so `navigateAfterSave` never reaches the prompt.
	onNavigate(async (nav) => {
		if (!dirty || leaving) return;
		const to = nav.to?.url;
		if (to && to.pathname === page.url.pathname && to.search === page.url.search) return;
		const token = nav.to?.url.href;
		if (!(await guardNavigation())) return;
		if (!token) return;
		// A refused departure is re-issued as a `goto`, not replayed as the
		// original type: replaying a `popstate` from an `onNavigate` callback
		// loops on the history entry it is trying to leave.
		// eslint-disable-next-line svelte/no-navigation-without-resolve -- the target is the href SvelteKit already resolved for this navigation.
		void goto(token);
	});

	// The user can reach a page through history or a stale link; the edits
	// are gone by then, so only the explanation is left to show.
	$effect(() => {
		if (!leaving || !dirty) return;
		toast({ message: m.doc_form_unsaved_blocked() });
		leaving = false;
	});

	const saveLabel = $derived(
		mode === 'create'
			? saving
				? m.common_creating()
				: m.common_create()
			: saving
				? m.common_saving()
				: m.common_save()
	);

	function fieldError(fieldKey: string): string | undefined {
		const list = fieldErrors[fieldKey];
		return list && list.length > 0 ? list.map((e) => e.message).join(' · ') : undefined;
	}

	// Fallback form url fields run the same commit the template form's
	// `input-text` node uses (B-294): the implied `https://` chrome shows
	// while the text carries no scheme, and on blur a dotted bare host is
	// completed while an unstorageable value keeps the user's raw text and
	// shows its field error, before the save 422 lands in the same slot.
	// The commit error takes precedence over a backend error, like
	// `DvtInputText` does.
	let urlBlurErrors = $state<Record<string, string>>({});

	function commitFallbackUrl(fieldKey: string): void {
		const v = values[fieldKey];
		if (typeof v !== 'string') return;
		delete urlBlurErrors[fieldKey];
		const fixed = ensureAbsoluteUrl(v);
		const invalid = urlFieldError(fixed);
		if (invalid !== null) {
			urlBlurErrors[fieldKey] = invalid;
			return;
		}
		if (fixed !== v) values[fieldKey] = fixed;
	}

	function fallbackFieldError(fieldKey: string): string | undefined {
		return anyBlurErrors[fieldKey] ?? urlBlurErrors[fieldKey] ?? fieldError(fieldKey);
	}

	// F10-N2: the fallback form's plain text input edits a non-scalar `any`
	// field as JSON text — the same contract the template path's `DvtInputText`
	// applies. The input shows the serialized structure; the change commit
	// parses the text back into the bag. Text equal to the serialized stored
	// value commits nothing (an untouched save keeps the original object), and
	// text that fails to parse binds nothing: the last valid structure stays,
	// the field error names the problem, and `setStructuredValidity` gates the
	// form-wide save like the other structured fields (B-118).
	let anyBlurErrors = $state<Record<string, string>>({});

	/** JSON text for a bag value that is an object or array; `null` for every
	 * scalar shape — those keep the plain-text edit. */
	function anyDisplayText(fieldKey: string): string | null {
		const v = values[fieldKey];
		return v !== null && typeof v === 'object' ? JSON.stringify(v) : null;
	}

	function commitFallbackAny(fieldKey: string, text: string): void {
		const current = values[fieldKey];
		if (current !== null && typeof current === 'object' && text === JSON.stringify(current)) {
			delete anyBlurErrors[fieldKey];
			setStructuredValidity(fieldKey, true);
			return;
		}
		if (text === '') {
			values[fieldKey] = '';
			delete anyBlurErrors[fieldKey];
			setStructuredValidity(fieldKey, true);
			return;
		}
		try {
			const parsed: unknown = JSON.parse(text);
			values[fieldKey] = parsed === null ? '' : parsed;
			delete anyBlurErrors[fieldKey];
			setStructuredValidity(fieldKey, true);
		} catch {
			anyBlurErrors[fieldKey] = m.doc_structured_invalid_json();
			setStructuredValidity(fieldKey, false);
		}
	}

	/** Navigate after a successful save — back to `?from=` when present
	 * (the form entry is replaced, so it never stays in history), otherwise
	 * to the show page.
	 *
	 * The save is a sanctioned departure: `leaving` is set before `goto`, so
	 * the route guard above does not ask to discard edits that were just
	 * written. `invalidateAll` rides the `goto` call — invalidating first
	 * would re-run this page's load under the form, and a create holds no
	 * document id to re-load.
	 *
	 * One exception: a freshly created `iam.Account` always lands on its
	 * show page, even with `?from=`. A new account has an unresolved
	 * bootstrap (the invite lives on the show page) — returning to the
	 * listing hides that next step, which is the QB-09 report. */
	async function navigateAfterSave(savedId: string) {
		leaving = true;
		const isAccountCreate = mode === 'create' && def.domain === 'iam' && def.doctype === 'Account';
		if (returnHref && !isAccountCreate) {
			// eslint-disable-next-line svelte/no-navigation-without-resolve -- returnHref is the sanitized `?from=` pathname of the host surface, not a route id; the rule cannot see through the query param.
			await goto(returnHref, { replaceState: true, invalidateAll: true });
			return;
		}
		await goto(
			resolve('/[domain=notApi]/[doctype]/[id]', {
				domain: encodeURIComponent(def.domain),
				doctype: encodeURIComponent(def.doctype),
				id: encodeURIComponent(savedId)
			}),
			{ invalidateAll: true }
		);
	}

	async function handleSave() {
		errorMsg = null;
		fieldErrors = {};
		urlBlurErrors = {};
		anyBlurErrors = {};
		generalErrors = [];
		// Client-side gate (B-118): a structured field whose text does not
		// parse must not reach the wire. Block the save; each offending
		// widget keeps its field error visible, and the banner names the
		// block for a field the header button may have scrolled away.
		if (Object.keys(structuredInvalid).length > 0) {
			errorMsg = m.doc_form_structured_invalid();
			return;
		}
		// Same gate for the color fields (F02-N1): the banner names the
		// offending fields; each widget keeps its field error visible.
		if (Object.keys(colorInvalid).length > 0) {
			const names = Object.keys(colorInvalid).map(
				(key) => def.fields.find((f) => f.key === key)?.title ?? humanize(key)
			);
			errorMsg = m.doc_form_color_invalid({ fields: names.join(', ') });
			return;
		}
		saving = true;
		try {
			// B-191: wait for every in-flight field stage so the handles sit in
			// `values` before the diff runs. A stage that starts while we wait
			// (a change event the save click itself committed) joins the wait on
			// the next pass. A failed stage stops the save loudly — the inline
			// field error carries the reason.
			for (;;) {
				const entries = [...pendingFieldStages.entries()];
				if (entries.length === 0) break;
				const results = await Promise.allSettled(entries.map(([, stage]) => stage));
				const failed = results.findIndex((r) => r.status === 'rejected');
				if (failed !== -1) {
					// Name the failing field's own banner (a secret stage vs a file
					// upload); the widget keeps the detailed inline error.
					errorMsg = pendingFieldStageLabels.get(entries[failed][0]) ?? m.doc_secret_stage_failed();
					return;
				}
			}
			let savedId: string | null = null;
			let saved: DocumentResponse<Record<string, unknown>> | null = null;
			if (mode === 'create') {
				// Send only the fields the form renders. The create bag seeds every
				// editable field of the definition, and the backend field guard
				// refuses protected fields (e.g. `iam.Account.mfa_enabled`) in a
				// form write with a 422. A template form keeps its input fields; a
				// fallback form keeps its visible editable fields.
				const renderedKeys = view.template
					? templateInputFields(view.template)
					: fallbackFields.map((f) => f.key);
				const patch = buildFormCreate(filterFormValues(values, renderedKeys), def);
				// Strip the `__relation_drafts__` bag — it is a synthetic key the form
				// uses to stage editable-relation drafts, not a real content field.
				delete patch[DRAFTS_KEY];
				const memberOf = def.member_of;
				if (isChildCreate && memberOf) {
					// parentValue holds the picked record id (the bare projection id)
					// or the `?parent=` deep-link token. Both forms address the parent
					// row on the nested route — the route resolves the id shapes like
					// the backend's canonical_doc_id. An empty value still gates the
					// save. Do not strip a prefix here: a seeded row id already
					// carries the `{domain}.{Doctype}.` prefix, and stripping it
					// would address a row that does not exist.
					if (!parentValue) {
						parentGateError = m.doc_form_parent_required({ doctype: memberOf });
						return;
					}
					// A broken link already shows in the picker — do not send a
					// doomed nested call (the backend would 404 on the rel).
					if (!parentRel) return;
					const created = await driver
						.domain(def.domain)
						.doctype(memberOf)
						.doc(parentValue)
						.children(parentRel)
						.create(patch);
					savedId = created.meta.id;
					saved = created;
				} else {
					const created = await driver.domain(def.domain).doctype(def.doctype).create(patch);
					savedId = created.meta.id;
					saved = created;
				}
			} else if (doc) {
				// The persisted content is the diff baseline: the bag was seeded from
				// it, so an untouched save emits an empty patch — Lua-guarded
				// immutable fields (iam.Roles.name, app.App.slug, …) refuse any
				// patch that carries the key, even unchanged.
				const patch = buildFormPatch(values, def, doc.data);
				delete patch[DRAFTS_KEY];
				await driver.domain(def.domain).doctype(def.doctype).doc(doc.meta.id).update(patch);
				// Advance the dirty baseline so the gate clears without a reload —
				// a child-row failure below keeps the user on the page, and the
				// parent edits are saved by then.
				persisted = { ...persisted, ...patch };
				persistedIdentity = `${doc.meta.id}:${doc.meta.version}`;
				savedId = doc.meta.id;
			}

			// A create that does not navigate (a child-row failure keeps the user
			// on the form) adopts the stored document as its new baseline, so the
			// gate reports only edits made after the save. The content is coerced
			// field by field so it reads the same as the bag: a stored value the
			// builder coerces (e.g. an explicit `null` against a seeded `''`) must
			// not keep the form looking dirty.
			if (saved) {
				const stored = coerceBag(saved.data, def);
				createdDoc = { ...saved, data: stored };
				// The create payload carries only the rendered fields, while the bag
				// keeps every seeded field. Carry the seed defaults under the stored
				// content: an unsent default must not read as an edit.
				persisted = { ...coerceBag(seedCreateValues(def), def), ...stored };
				persistedIdentity = `${saved.meta.id}:${saved.meta.version}`;
			}

			// Children persistence runs only when the parent saved successfully —
			// a failed parent create (e.g. validation 422) skips child mutation
			// since the parent id is not yet known / stable.
			if (savedId) {
				const outcomes = await persistChildDrafts(savedId);
				if (outcomes.length > 0) {
					// Surface per-relation errors in the banner — keep the user on the
					// edit page so they can fix the failing rows in place.
					const messages = outcomes.flatMap((o) =>
						Object.entries(o.errors).map(([rowId, msg]) => `${o.label} (${rowId}): ${msg}`)
					);
					if (messages.length > 0) {
						errorMsg = m.doc_form_children_failed();
						generalErrors = messages.map((m) => ({ message: m }) as ValidationError);
					} else {
						await navigateAfterSave(savedId);
						return;
					}
				} else {
					await navigateAfterSave(savedId);
					return;
				}
			}
		} catch (e) {
			// Surface backend validation details when the backend returns a
			// structured 422. Field-scoped errors go inline on each input;
			// non-field errors (script/RBAC/compute/schema) go in the banner.
			if (e instanceof DataSourceError) {
				const banner = toBannerError(e);
				errorMsg = banner.message;
				const grouped = groupFieldErrors(e.details);
				fieldErrors = grouped.fieldErrors;
				// Surface every structured detail in the banner too — not just the
				// non-field errors. A bare "Document validation failed" headline is
				// unhelpful when the failing inputs are not visible (e.g. a template
				// mismatch), and the field-scoped lines make the failure actionable.
				generalErrors = banner.details.map((m) => ({ message: m }) as ValidationError);
			} else {
				errorMsg = errorMessage(
					e,
					mode === 'create' ? m.common_create_failed() : m.common_save_failed()
				);
				fieldErrors = {};
				generalErrors = [];
			}
		} finally {
			saving = false;
		}
	}

	// `Mod+S` / `Mod+Enter` save — the same path as the Save button. Mod-combos
	// fire from typing targets by design (the focus sits in a field when the
	// user saves); `handleSave` guards itself against double submits.
	$effect(() => {
		return registerRouteShortcuts([
			{
				id: 'form.save',
				keys: 'Mod+S',
				label: m.shortcuts_doc_save(),
				group: 'document',
				handler: () => {
					if (saving) return false;
					void handleSave();
					return true;
				}
			},
			{
				id: 'form.save-enter',
				keys: 'Mod+Enter',
				label: m.shortcuts_doc_save(),
				group: 'document',
				handler: () => {
					if (saving) return false;
					void handleSave();
					return true;
				}
			}
		]);
	});

	// ── Editable relation persistence ───────────────────────────────────────
	//
	// Walks the rendered view template for `relation` nodes marked `editable: true`,
	// reads each one's drafts (staged by `DvtRelation` under `values[DRAFTS_KEY]`),
	// and issues the per-row create / update / delete calls against
	// `doc(parentId).children(rel)`. The contract honors the event-sourcing model —
	// each child mutation is independent, and partial failures are reported back
	// to the caller so the form can surface them without losing successful saves.

	/** A `relation` node discovered in the form template. */
	interface EditableRelation {
		rel: string;
		label: string;
		qualifiedDoctype: string;
	}

	/** DFS the view template for editable `relation` nodes. */
	function collectEditableRelations(node: TemplateNode | null): EditableRelation[] {
		if (!node) return [];
		const out: EditableRelation[] = [];
		const stack: TemplateNode[] = [node];
		while (stack.length > 0) {
			const n = stack.pop()!;
			if (n.type === 'relation' && n.editable && n.source.kind === 'children') {
				out.push({
					rel: n.source.rel,
					label: n.label,
					qualifiedDoctype: n.doctype
				});
			}
			// Recurse into all child slots. Each structural node has its own
			// `children?: TemplateNode[]` (or, for `tabs`, `tabs[].children`).
			if (n.type === 'tabs') {
				for (const tab of n.tabs) stack.push(...tab.children);
			} else if ('children' in n && Array.isArray(n.children)) {
				stack.push(...(n.children as TemplateNode[]));
			} else if ('else' in n && Array.isArray(n.else)) {
				stack.push(...(n.else as TemplateNode[]));
			}
		}
		return out;
	}

	/**
	 * Fallback-form children (B-314): one editable `DvtRelation` per
	 * `def.children` entry, rendered straight from the definition. The node
	 * objects are memoised in the derived so a parent re-render does not
	 * hand `DvtRelation` a fresh template and re-fetch its rows.
	 */
	const fallbackChildRelations = $derived.by<
		Array<{ entry: EditableRelation; node: RelationNode }>
	>(() =>
		buildFallbackChildRelations(def, true).map((r) => ({
			entry: { rel: r.rel, label: r.label, qualifiedDoctype: r.qualifiedDoctype },
			node: r.node
		}))
	);

	/** All editable relations discovered in the form view template. Without a
	 *  template (the fallback form), every `def.children` entry becomes an
	 *  editable relation section instead (B-314) — the same drafts-bag
	 *  persistence serves both paths. */
	const editableRelations = $derived(
		view.template
			? collectEditableRelations(view.template)
			: fallbackChildRelations.map((r) => r.entry)
	);

	/** Fetch the relation doctype's parsed definition. Memoised per qualified id. */
	const childDefCache = $state<Map<string, DoctypeDef>>(new Map());
	async function loadChildDef(qualified: string): Promise<DoctypeDef | undefined> {
		const cached = childDefCache.get(qualified);
		if (cached) return cached;
		const raw = driver.getDoctypeDefinition(qualified);
		if (raw) {
			const def = parseDoctypeDef(raw);
			childDefCache.set(qualified, def);
			return def;
		}
		const reg = await DoctypeRegistry.cached(driver);
		const registered = reg.doctypeDefinitions.get(qualified);
		if (registered) {
			const def = parseDoctypeDef(registered);
			childDefCache.set(qualified, def);
			return def;
		}
		return undefined;
	}

	/**
	 * Persist every editable relation's drafts. Walks `values[DRAFTS_KEY]` to find
	 * the staged drafts, fetches each relation doctype's definition (cached after
	 * first load), and issues the per-child operations.
	 *
	 * Returns an empty array when the form has no editable relations; otherwise a
	 * per-relation outcome summary the caller surfaces in the error banner.
	 */
	async function persistChildDrafts(parentId: string): Promise<ChildSaveOutcome[]> {
		if (editableRelations.length === 0) return [];

		const bag = values[DRAFTS_KEY] as
			| Record<string, Array<{ id: string; values: Record<string, unknown>; deleted?: boolean }>>
			| undefined;
		if (!bag) return [];

		const outcomes: ChildSaveOutcome[] = [];
		for (const rel of editableRelations) {
			const drafts = bag[rel.rel];
			if (!drafts || drafts.length === 0) continue;
			const childDef = await loadChildDef(rel.qualifiedDoctype);
			if (!childDef) {
				outcomes.push({
					rel: rel.rel,
					label: rel.label,
					errors: { '-1': m.doc_form_schema_unavailable() },
					saved: 0
				});
				continue;
			}

			// Fetch current rows so `computeChildOps` can diff drafts against them.
			// `items: 1000` is the backend's `MAX_ITEMS` — the child list honors
			// `items` now, so a smaller window would make the diff blind to
			// older rows (an update draft past the window would create a
			// duplicate). The children REST route is keyed by the PARENT's
			// domain + doctype (`/Api/:parentDomain/:parentDoctype/:id/:rel`),
			// not the child's. `rel.qualifiedDoctype` is the child doctype name —
			// using it here would produce `/Api/.../:childDoctype/:parentId/:rel`,
			// which the backend's RestRoutes rejects with 404 "Unknown child".
			// The parent's domain / doctype come from `def` (already in scope —
			// the parent doctype definition).
			const parentDomain = def.domain;
			const parentDoctype = def.doctype;
			let existing: Array<{ id: string; data: Record<string, unknown> }> = [];
			try {
				const res = await driver
					.domain(parentDomain)
					.doctype(parentDoctype)
					.doc(parentId)
					.children(rel.rel)
					.list({ items: 1000 });
				existing = (
					res.data as unknown as Array<{
						meta: { id: string };
						data: Record<string, unknown>;
					}>
				).map((r) => ({ id: r.meta.id, data: r.data ?? {} }));
			} catch {
				// Swallow — we proceed with an empty existing set; new rows create
				// fresh children, and update/delete diffs no-op when a row is gone.
				// Most rows in an edit form were seeded from `DvtRelation`'s own list,
				// so this is only a fallback for the unusual case where the listing
				// has been pruned between load and save.
			}

			const ops = computeChildOps(drafts, existing, childDef);
			const outcome: ChildSaveOutcome = {
				rel: rel.rel,
				label: rel.label,
				errors: {},
				saved: 0
			};
			for (const op of ops) {
				try {
					const childColl = driver
						.domain(parentDomain)
						.doctype(parentDoctype)
						.doc(parentId)
						.children(rel.rel);
					if (op.op === 'create') {
						await childColl.create(op.content);
						outcome.saved++;
					} else if (op.op === 'update') {
						await childColl.doc(op.id).update(op.patch);
						outcome.saved++;
					} else {
						await childColl.doc(op.id).delete();
						outcome.saved++;
					}
				} catch (e) {
					outcome.errors[op.op === 'create' ? '-1' : op.id] = errorMessage(
						e,
						m.common_save_failed()
					);
				}
			}
			outcomes.push(outcome);
		}
		return outcomes;
	}
</script>

<svelte:head>
	<title>{headerTitle}</title>
</svelte:head>

<div class="doctype-form">
	<DoctypeHeader
		color={def.color}
		{backHref}
		backLabel={def.doctype}
		version={mode === 'edit' ? doc?.meta.version : undefined}
	>
		{#snippet title()}
			<span class="head-title-text">{headerTitle}</span>
			{#if dirty}
				<span class="unsaved-marker" data-unsaved-marker>
					<TriangleAlert size={12} strokeWidth={2.4} aria-hidden="true" />
					{m.doc_form_unsaved_marker()}
				</span>
			{/if}
		{/snippet}
		{#snippet actions()}
			<Button href={backHref} variant="ghost" size="sm" disabled={saving} onclick={onBackClick}
				>{m.common_cancel()}</Button
			>
			<Button variant="primary" size="sm" disabled={saving} onclick={handleSave}>
				{#snippet iconLeft()}
					<Save size={14} strokeWidth={2} aria-hidden="true" />
				{/snippet}
				{saveLabel}
			</Button>
		{/snippet}
	</DoctypeHeader>

	{#if dirty && !errorMsg}
		<p class="unsaved-hint" role="status" data-unsaved-hint>
			<TriangleAlert size={14} strokeWidth={2.2} aria-hidden="true" />
			{m.doc_form_unsaved_hint()}
		</p>
	{/if}

	{#if errorMsg}
		<AlertBanner message={errorMsg} details={generalErrors.map((e) => e.message)} />
	{/if}

	<div class="doctype-form-body">
		<div class="doctype-form-content">
			{#if isChildCreate}
				<div class="parent-picker">
					<ReferencePicker
						label={m.doc_form_parent_label({ doctype: def.member_of ?? '' })}
						helper={m.doc_form_parent_helper({ doctype: def.member_of ?? '' })}
						required
						doctype={parentQualified ?? undefined}
						{driver}
						bind:value={parentValue}
						error={parentPickerError}
						disabled={saving}
					/>
				</div>
			{/if}
			{#if view.template}
				<DocumentViewTemplate
					template={view.template}
					document={(formDoc ?? emptyDoc) as DocumentResponse}
					{values}
					{def}
					{fieldErrors}
					{registerFieldStage}
					onfieldvalidity={setColorValidity}
					{driver}
				/>
			{:else}
				<div class="fallback-form">
					{#each fallbackFields as field (field.key)}
						{#if field.type === 'boolean'}
							<Toggle
								label={field.title ?? humanize(field.key)}
								error={fieldError(field.key)}
								checked={(values[field.key] as boolean | undefined) ?? false}
								onchange={(checked) => (values[field.key] = checked)}
							/>
						{:else if field.type === 'enum'}
							<Select
								label={field.title ?? humanize(field.key)}
								required={field.required}
								placeholder={m.doc_form_select_placeholder()}
								options={(field.values ?? []).map((v) => ({
									value: v.key,
									label: v.label ?? humanize(v.key)
								}))}
								error={fieldError(field.key)}
								bind:value={values[field.key] as string}
							/>
						{:else if field.type === 'longtext'}
							<label class="fallback-label" for="ff-{field.key}"
								>{field.title ?? humanize(field.key)}</label
							>
							<textarea
								id="ff-{field.key}"
								class="fallback-longtext"
								class:fallback-longtext-err={fieldError(field.key)}
								rows="5"
								aria-invalid={fieldError(field.key) ? true : undefined}
								bind:value={values[field.key] as string}></textarea>
							{#if fieldError(field.key)}
								<span class="fallback-err" role="alert">{fieldError(field.key)}</span>
							{/if}
						{:else if field.type === 'duration'}
							<DurationInput
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								bind:value={values[field.key] as number | ''}
							/>
						{:else if field.type === 'datetime'}
							<DatetimePicker
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								bind:value={values[field.key] as string}
							/>
						{:else if field.type === 'date'}
							<DatetimePicker
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								granularity="date"
								bind:value={values[field.key] as string}
							/>
						{:else if field.type === 'period'}
							<PeriodPicker
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								mode="datetime"
								bind:value={values[field.key] as PeriodValue}
							/>
						{:else if field.type === 'dateperiod'}
							<PeriodPicker
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								mode="date"
								bind:value={values[field.key] as PeriodValue}
							/>
						{:else if field.type === 'money'}
							<MoneyInput
								label={field.title ?? humanize(field.key)}
								required={field.required}
								preferredCurrency={field.currency}
								error={fieldError(field.key)}
								bind:value={values[field.key] as MoneyValue | ''}
							/>
						{:else if field.type === 'color'}
							<!-- ColorInput owns the value through `onchange` (the Input
							     contract): the bag entry is undefined for an unset
							     field, and a bind would fall into the bindable's
							     default — a fake color displayed for an empty one. A
							     raw text input here is how `#BBB` / `rgba(...)` used
							     to reach the PATCH and store 8-digit forms the
							     display pipeline cannot serve. -->
							<ColorInput
								label={field.title ?? humanize(field.key)}
								placeholder="#RRGGBB"
								value={(values[field.key] as string) ?? ''}
								onchange={(next) => (values[field.key] = next)}
								onvaliditychange={(ok) => setColorValidity(field.key, ok)}
							/>
						{:else if field.type === 'reference' && field.collection}
							<!-- Collection reference — stores a JSON array of qualified ids,
							     edited as a chip list, never as raw text. -->
							<ReferenceListEditor
								label={field.title ?? humanize(field.key)}
								required={field.required}
								doctype={refTargetDoctype(field)}
								filter={field.filter}
								{driver}
								error={fieldError(field.key)}
								bind:value={values[field.key] as string[]}
							/>
						{:else if field.type === 'array' && field.items?.type === 'reference'}
							<!-- Array-of-reference stores the same token array (the show
							     side renders it through the reference kind) — same editor,
							     with the target declared on the item definition. -->
							<ReferenceListEditor
								label={field.title ?? humanize(field.key)}
								required={field.required}
								doctype={refTargetDoctype(field.items)}
								filter={field.items.filter}
								{driver}
								error={fieldError(field.key)}
								bind:value={values[field.key] as string[]}
							/>
						{:else if field.type === 'object' || field.type === 'array' || field.type === 'dictionary'}
							<StructuredInput
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								{field}
								id="ff-{field.key}"
								bind:value={values[field.key]}
								onvaliditychange={(ok) => setStructuredValidity(field.key, ok)}
							/>
						{:else if field.type === 'secret'}
							<DvtInputSecret
								template={secretNode(field)}
								document={(formDoc ?? emptyDoc) as DocumentResponse}
								{values}
								{def}
								{fieldErrors}
								{registerFieldStage}
							/>
						{:else if field.type === 'file'}
							<!-- A `file` field stores an artifact id — upload through the same
							     uploader the DVT path uses, never a raw textbox. -->
							<DvtInputFile
								template={fileNode(field)}
								document={(formDoc ?? emptyDoc) as DocumentResponse}
								{values}
								{def}
								{fieldErrors}
								{registerFieldStage}
							/>
						{:else if field.type === 'url'}
							<Input
								label={field.title ?? humanize(field.key)}
								required={field.required}
								prefix={urlAdornment(
									typeof values[field.key] === 'string' ? (values[field.key] as string) : undefined
								)}
								error={fallbackFieldError(field.key)}
								oninput={() => delete urlBlurErrors[field.key]}
								onchange={() => commitFallbackUrl(field.key)}
								bind:value={values[field.key] as string}
							/>
						{:else if field.type === 'reference' && !field.collection}
							<!-- Single-value references only: the picker binds one scalar.
							     A collection reference binds the chip list editor above. -->
							<ReferencePicker
								label={field.title ?? humanize(field.key)}
								required={field.required}
								doctype={refTargetDoctype(field)}
								filter={field.filter}
								{driver}
								error={fieldError(field.key)}
								bind:value={values[field.key] as string}
							/>
						{:else if field.type === 'any' && anyDisplayText(field.key) !== null}
							<!-- A non-scalar `any` value edits as JSON text (F10-N2) — the
							     same contract the template path's `DvtInputText` applies.
							     No bind: the input shows the serialized structure,
							     oninput keeps the draft out of the bag, and the change
							     commit parses the text back. -->
							<Input
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fallbackFieldError(field.key)}
								oninput={() => {
									if (anyDisplayText(field.key) !== null) delete anyBlurErrors[field.key];
								}}
								onchange={(e) =>
									commitFallbackAny(field.key, (e.currentTarget as HTMLInputElement).value)}
								value={anyDisplayText(field.key) ?? (values[field.key] as string)}
							/>
						{:else}
							<Input
								type={field.type === 'integer' ? 'number' : 'text'}
								label={field.title ?? humanize(field.key)}
								required={field.required}
								error={fieldError(field.key)}
								bind:value={values[field.key] as string}
							/>
						{/if}
					{/each}
					{#each fallbackChildRelations as rel (rel.entry.rel)}
						<DvtRelation
							template={rel.node}
							document={(formDoc ?? emptyDoc) as DocumentResponse}
							{driver}
							{values}
							{def}
							{fieldErrors}
						/>
					{/each}
				</div>
			{/if}
		</div>
	</div>
</div>

<style>
	/* The form grows naturally; AppShell's `.main` owns the page scrollbar.
	   The content wrapper (not the scroll container) caps the line length so
	   inputs stay usable on wide screens. */
	.doctype-form {
		position: relative;
		min-height: 100%;
		display: flex;
		flex-direction: column;
	}

	.doctype-form-body {
		flex: 1;
		padding: 24px;
	}

	.doctype-form-content {
		max-width: 1040px;
	}

	/* ── Fallback form (no `kind: form` template) ── */
	.fallback-form {
		display: flex;
		flex-direction: column;
		gap: 14px;
	}

	/* Composition parent picker — sits above the template/fallback form. */
	.parent-picker {
		margin-bottom: 14px;
	}

	.fallback-label {
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text-2);
	}

	.fallback-longtext {
		font-family: var(--font-sans);
		font-size: 13px;
		line-height: 1.5;
		padding: 9px 11px;
		color: var(--text);
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r);
		outline: none;
		resize: vertical;
		min-height: 80px;
		transition:
			border-color 0.12s,
			box-shadow 0.12s;
	}

	.fallback-longtext:focus {
		border-color: var(--accent);
		box-shadow: 0 0 0 3px var(--accent-weak);
	}

	.fallback-longtext-err {
		border-color: var(--danger);
	}

	.fallback-longtext-err:focus {
		border-color: var(--danger);
		box-shadow: 0 0 0 3px var(--danger-weak);
	}

	.fallback-err {
		font-size: 11.5px;
		color: var(--danger);
		margin-top: 2px;
	}

	/* ── Unsaved-changes signals (explicit save) ── */
	/* The header title keeps the h1 type; the marker rides beside it. */
	.head-title-text {
		font: inherit;
	}

	.unsaved-marker {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		margin-left: 10px;
		padding: 2px 8px;
		border-radius: var(--r-pill);
		border: 1px solid color-mix(in srgb, var(--warn) 38%, transparent);
		background: var(--warn-weak);
		color: var(--text);
		font-family: var(--font-sans);
		font-size: 11.5px;
		font-weight: 600;
		line-height: 18px;
		letter-spacing: 0;
		white-space: nowrap;
		vertical-align: middle;
	}

	.unsaved-marker :global(svg) {
		color: var(--warn);
		flex: none;
	}

	/* The line under the header names the way out — Save is the only write. */
	.unsaved-hint {
		display: flex;
		align-items: center;
		gap: 8px;
		margin: 0;
		padding: 8px 24px;
		font-size: 12.5px;
		color: var(--text);
		background: var(--warn-weak);
		border-bottom: 1px solid color-mix(in srgb, var(--warn) 24%, transparent);
	}

	.unsaved-hint :global(svg) {
		color: var(--warn);
		flex: none;
	}
</style>
