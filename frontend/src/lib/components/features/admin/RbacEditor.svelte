<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import Button from '../../primitives/actions/Button.svelte';
	import Select from '../../primitives/forms/Select.svelte';
	import { errorMessage } from '$lib/datasource/bannerError.js';
	import { Trash2, Plus, ExternalLink, TriangleAlert } from '@lucide/svelte';
	import RbacMatrix from './RbacMatrix.svelte';
	import TemplatePickerDrawer from './TemplatePickerDrawer.svelte';
	import TemplateCompareDialog from './TemplateCompareDialog.svelte';
	import NewTemplateDialog from './NewTemplateDialog.svelte';
	import {
		buildTree,
		loadState,
		serializeState,
		roleOptions,
		emptyRow,
		type EditorState,
		type ScopeValue,
		type RoleContent,
		type PermissionRaw,
		type TemplateListItem
	} from './rbacModel.js';
	import {
		mergeTemplates,
		diffPermissionLines,
		templateDotColor,
		type LineOrigins,
		type TagOrigins,
		type TemplateContentLike
	} from './roleTemplates.js';
	import { humanizeRoleName } from '$lib/authorization/roleMembership.js';
	import { CONNECTIVITY_CHANNELS, type RoleDerivedFrom } from '$lib/iam/content.js';
	import {
		normalizeVisibleTags,
		tagMapsEqual,
		visibleTagsPatch,
		type VisibleTagsMap,
		type VisibleTagsPatch
	} from '$lib/iam/roleTags.js';
	import { resolve } from '$app/paths';
	import { confirm } from '$lib/confirm.svelte';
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
	 * The roles editor — pick a role, then edit what it grants.
	 *
	 * A role is in one of two modes (`doc/frontend/access-roles.md` →
	 * Role modes):
	 *
	 * - **Composed** — the role follows role templates; its rights are the
	 *   live merge of those templates (`mergeTemplates`), rendered with
	 *   origin dots. Editing a *right* (a picker or a tag) turns it into a
	 *   custom role — the first touch opens the amber detach bar and the
	 *   confirmed save writes `permissions` + `visible_tags`, which the
	 *   backend converts (fills `derived_from`, empties `template_refs`).
	 *   Changing the *composition* (template chips) never detaches: it saves
	 *   `template_refs` alone and the server re-merges.
	 * - **Custom** — hand-authored rights, editable in place. A custom role
	 *   that came from templates shows its provenance strip (with a stale
	 *   warning when a template changed since the detach) and can rebuild
	 *   from its old templates: the click confirms — the custom rights are
	 *   replaced by the merge — then saves `template_refs` at once, so no
	 *   unsaved draft lingers for the leave gate to discard.
	 *
	 * The host owns persistence: `onsave` receives a partial payload
	 * (`template_refs` for a composed save, `permissions` + `visible_tags`
	 * for a custom save), and the host issues the document update.
	 */

	/** The partial write payload `onsave` receives. */
	export interface RoleSavePayload {
		/** Composed save: the ordered template names (server re-merges). */
		template_refs?: string[];
		/** Custom save: the hand-authored rights. `visible_tags` is a merge
		 * patch — a removed entry travels as an explicit `null`. */
		permissions?: PermissionRaw[];
		visible_tags?: VisibleTagsPatch;
	}

	/** A list item of the `iam.RoleTemplate` collection. */
	type TemplateItem = TemplateListItem;

	let {
		registry,
		domains = [],
		roles = [],
		selectedRoleId = $bindable(''),
		templates = [],
		templateMidByName = new Map<string, string>(),
		accountNames = new Map<string, string>(),
		onsave,
		onnew,
		ondelete,
		onsavetemplate,
		memberCountByRoleName = new Map<string, number>(),
		assignmentsRoute = '/Configure/access/assignments',
		templatesUnavailable = false
	}: {
		/** Map of `{domain}.{Doctype}` → doctype definition record. */
		registry: Map<string, Record<string, unknown>>;
		/** Domain docs (`core.Domain` list items) for colour / description. */
		domains?: { id: string; data: Record<string, unknown> }[];
		/** Roles (`iam.Roles` list items) for the picker. The connectivity and
		 * budget fields drive the read-only powers strip under the role bar. */
		roles?: {
			data: {
				name?: string;
				description?: string;
				connectivity?: string[];
				assistant_token_budget?: number | null;
				template_refs?: string[];
			};
			/** Document metadata. `mid` is the last mutation id — the role
			 * identity the baseline effect keys on (a same-name recreate gets a
			 * new mid). */
			meta?: { mid?: string };
		}[];
		/** Selected role id (name). Bindable so a host page can drive it
		 * (e.g. deep-link via `?role=` and stay in sync with the URL).
		 * When changed, state is reloaded. */
		selectedRoleId?: string;
		/** Role templates (`iam.RoleTemplate` list items) — the documents the
		 * merge and the built-from strip read. */
		templates?: TemplateItem[];
		/** Template name → current `meta.mid`, for the stale-detach check. */
		templateMidByName?: Map<string, string>;
		/** Account id → display name, for the "detached by" provenance. */
		accountNames?: Map<string, string>;
		/** Persist a role write. `payload.template_refs` = composed save (the
		 * server re-merges the templates); `permissions` + `visible_tags` =
		 * custom save (a composed role detaches). Resolving allows the editor
		 * to clear its dirty flag. Reject to surface a save error. */
		onsave?: (roleName: string, payload: RoleSavePayload) => Promise<void>;
		/** Open the host's new-role dialog. No payload — the host owns the
		 * creation flow and refreshes `roles` + `selectedRoleId` on success. */
		onnew?: () => void;
		/** Delete the named role. The host issues the delete mutation, refreshes
		 * `roles`, and clears `selectedRoleId` when the deleted role was current.
		 * Rejects to surface an error (e.g. the backend Lua guard refusing the
		 * delete because accounts still hold the role). */
		ondelete?: (roleName: string) => Promise<void>;
		/** Save the current custom role's rights as a new template. The host
		 * creates the `iam.RoleTemplate` document; `follow` asks the host to
		 * additionally make this role follow the new template. Returns the
		 * same error shape the dialogs render (`null` on success). */
		onsavetemplate?: (
			payload: { name: string; label: string; description: string; follow: boolean },
			rights: { permissions: PermissionRaw[]; visible_tags: VisibleTagsMap }
		) => Promise<string | { message: string; details: string[] } | null>;
		/** Member counts per role `name`, derived from `iam.Account.roles`
		 * membership by the host. Drives the inline badge and the delete guard
		 * (a role with members cannot be deleted — the backend Lua hook enforces
		 * the same rule). */
		memberCountByRoleName?: Map<string, number>;
		/** Route to the role-to-account assignment page. Surfaced as a "Manage"
		 * link beside the member count so users can act on the count. */
		assignmentsRoute?: string;
		/** True when the host could not load the `iam.RoleTemplate` list (a
		 * missing read grant or a failed fetch). The built-from strip keeps the
		 * ref chips — the role document itself names them — but hides the
		 * per-template rights counts and the add control, and the build-from /
		 * rebuild actions hide too: the template documents they merge are not
		 * in hand. The host page renders the explanatory banner. */
		templatesUnavailable?: boolean;
	} = $props();

	// ── Tree build ─────────────────────────────────────────────────────────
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

	// ── Loaded role ────────────────────────────────────────────────────────
	const loadedRole = $derived.by<RoleContent | null>(() => {
		if (!selectedRoleId) return null;
		const role = roles.find((r) => (r.data.name ?? '') === selectedRoleId);
		if (!role) return null;
		return role.data as unknown as RoleContent;
	});

	const serverRefs = $derived(loadedRole?.template_refs ?? []);
	const serverComposed = $derived(serverRefs.length > 0);
	const derivedFrom = $derived<RoleDerivedFrom | null>(loadedRole?.derived_from ?? null);

	// ── Template documents for the merge ───────────────────────────────────
	const templateByName = $derived.by(() => {
		const map = new Map<string, TemplateContentLike>();
		for (const t of templates) {
			const name = t.data.name ?? '';
			if (name) map.set(name, t.data);
		}
		return map;
	});

	const templateLabels = $derived.by<Record<string, string>>(() => {
		const out: Record<string, string> = {};
		for (const t of templates) {
			const name = t.data.name ?? '';
			if (name) out[name] = t.data.label?.trim() || name;
		}
		return out;
	});

	function templatesFor(refs: string[]): TemplateContentLike[] {
		return refs.map((ref) => templateByName.get(ref) ?? { permissions: [], visible_tags: {} });
	}

	// ── Local composition state ────────────────────────────────────────────
	// workingRefs: the composition the user is building (chip edits in
	// composed mode, or a build-from-templates pick on a custom role).
	// localCustom: the user confirmed "Make custom & edit" on a composed
	// role this session — the editor now edits hand-authored rights whose
	// committed baseline is the merged state captured at confirm time.
	// pendingCompose: a custom role queued a build-from-templates through
	// the picker; the editor renders composed from `workingRefs` and the
	// save sends them. (A rebuild from the provenance strip never queues —
	// it confirms and persists at once.)
	let workingRefs = $state<string[]>([]);
	let localCustom = $state(false);
	let pendingCompose = $state(false);

	const composed = $derived((serverComposed && !localCustom) || pendingCompose);

	// ── Composed rendering: the live merge ────────────────────────────────
	const merged = $derived.by(() => {
		if (!composed) return null;
		return mergeTemplates(templatesFor(workingRefs), workingRefs);
	});
	const mergedState = $derived.by<EditorState>(() => {
		if (!merged) return {};
		return loadState({ permissions: merged.permissions });
	});

	// ── Custom rendering: hand-authored state ─────────────────────────────
	// `editorState` / `workingTags` hold the working copy; `committedState` /
	// `committedTags` the baseline `dirty` compares against.
	let editorState = $state<EditorState>({});
	let workingTags = $state<VisibleTagsMap>(normalizeVisibleTags(null));
	let committedState = $state<EditorState>({});
	let committedTags = $state<VisibleTagsMap>(normalizeVisibleTags(null));

	const mergedTags = $derived(merged ? merged.visible_tags : normalizeVisibleTags(null));

	// ── Display surfaces ───────────────────────────────────────────────────
	const displayState = $derived(composed ? mergedState : editorState);
	const displayTags = $derived(composed ? mergedTags : workingTags);
	const displayOrigins = $derived<LineOrigins | null>(
		composed ? (merged?.lineOrigins ?? null) : null
	);
	const displayTagOrigins = $derived<TagOrigins | null>(
		composed ? (merged?.tagOrigins ?? null) : null
	);
	const templateLabelsForMatrix = $derived(composed ? templateLabels : null);

	// ── Dirty ──────────────────────────────────────────────────────────────
	const refsDirty = $derived(JSON.stringify(workingRefs) !== JSON.stringify(serverRefs));
	const serialized = $derived(serializeState(editorState));
	const committedSerialized = $derived(serializeState(committedState));
	const stateDirty = $derived(JSON.stringify(serialized) !== JSON.stringify(committedSerialized));
	const tagsDirty = $derived(!tagMapsEqual(workingTags, committedTags));
	// A session detach (localCustom) is itself an unsaved change: the save
	// must materialize the captured rights on the now-custom role.
	const dirty = $derived(composed ? refsDirty : localCustom || stateDirty || tagsDirty);

	const isWildcard = $derived(
		(composed ? (merged?.permissions ?? []) : (loadedRole?.permissions ?? [])).some(
			(p) => p.action === '*' && p.on === '*.*'
		)
	);

	// ── Role switch + reload baseline ─────────────────────────────────────
	// The role identity whose content lives in the local state: the name plus
	// the document's last mutation id. The name alone is not an identity — a
	// role deleted out of band and recreated under the same name keeps the
	// name but gets a new `meta.mid`, so a name-only key would keep the
	// deleted role's rights as the baseline (F04-N4). A refresh of an
	// unchanged role keeps the same mid, so in-progress edits survive.
	const roleIdentity = $derived.by(() => {
		if (!selectedRoleId) return '';
		const role = roles.find((r) => (r.data.name ?? '') === selectedRoleId);
		const mid = role?.meta?.mid;
		return mid ? `${selectedRoleId}@${mid}` : selectedRoleId;
	});

	let committedIdentity = $state<string>('');

	$effect(() => {
		if (committedIdentity !== roleIdentity) {
			committedIdentity = roleIdentity;
			workingRefs = [...serverRefs];
			localCustom = false;
			pendingCompose = false;
			barOpen = false;
			if (serverComposed) {
				// The composed baseline comes from the merge; the custom editors
				// start from it if the user detaches this session.
				const base = mergeTemplates(templatesFor(serverRefs), serverRefs);
				committedState = deepClone(loadState({ permissions: base.permissions }));
				committedTags = deepClone(base.visible_tags);
			} else {
				committedState = deepClone(loadedState);
				committedTags = deepClone(normalizeVisibleTags(loadedRole?.visible_tags));
			}
			editorState = deepClone(committedState);
			workingTags = deepClone(committedTags);
		}
	});

	const loadedState = $derived.by<EditorState>(() => {
		if (!loadedRole) return {};
		return loadState(loadedRole);
	});

	/** Re-baseline the local state from the (just refreshed) server role —
	 * called after a successful save so `dirty` clears. */
	function resyncCommitted() {
		workingRefs = [...serverRefs];
		localCustom = false;
		pendingCompose = false;
		barOpen = false;
		if (serverComposed) {
			const base = mergeTemplates(templatesFor(serverRefs), serverRefs);
			committedState = deepClone(loadState({ permissions: base.permissions }));
			committedTags = deepClone(base.visible_tags);
		} else {
			committedState = deepClone(loadedState);
			committedTags = deepClone(normalizeVisibleTags(loadedRole?.visible_tags));
		}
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

	// ── The detach bar ─────────────────────────────────────────────────────
	// A rights touch on a composed role opens it; nothing mutates until the
	// user confirms. Confirm snapshots the merged content as the custom
	// baseline: the subsequent save stores exactly what the user sees.
	let barOpen = $state(false);

	function interceptEdit() {
		if (composed && !barOpen) barOpen = true;
	}

	function confirmDetachBar() {
		if (!merged) return;
		committedState = deepClone(mergedState);
		committedTags = deepClone(mergedTags);
		editorState = deepClone(mergedState);
		workingTags = deepClone(mergedTags);
		localCustom = true;
		barOpen = false;
	}

	function cancelDetachBar() {
		barOpen = false;
	}

	// ── Template chips (composed mode) ────────────────────────────────────
	let pickerOpen = $state(false);

	function removeTemplateRef(name: string) {
		workingRefs = workingRefs.filter((r) => r !== name);
	}

	async function handleDetach() {
		if (!selectedRoleId || !onsave) return;
		const refsText =
			serverRefs.map((r) => templateLabels[r] ?? r).join(' + ') || serverRefs.join(' + ');
		if (
			!(await confirm({
				title: m.rbac_detach_confirm_title(),
				message: m.rbac_detach_confirm_message({ templates: refsText }),
				confirmLabel: m.rbac_detach_confirm_button(),
				variant: 'danger'
			}))
		)
			return;
		saving = true;
		saveError = undefined;
		try {
			await onsave(selectedRoleId, { template_refs: [] });
			resyncCommitted();
		} catch (err) {
			saveError = errorMessage(err);
		} finally {
			saving = false;
		}
	}

	// ── Custom-role provenance strip ──────────────────────────────────────
	// A custom role that came from templates: `derived_from` carries the refs
	// it followed and each template's mutation id at detach time. A template
	// whose current `meta.mid` differs has changed since.
	const derivedRefs = $derived((derivedFrom?.refs ?? []).filter((r) => templateByName.has(r)));

	const staleRefs = $derived.by<string[]>(() => {
		const revisions = derivedFrom?.revisions ?? {};
		return derivedRefs.filter((r) => {
			const rev = revisions[r];
			const mid = templateMidByName.get(r);
			return rev !== undefined && mid !== undefined && rev !== mid;
		});
	});

	const detachedWhen = $derived.by<string | null>(() => {
		const at = derivedFrom?.detached_at;
		if (!at) return null;
		const d = new Date(at);
		return Number.isNaN(d.getTime())
			? null
			: d.toLocaleDateString(undefined, { dateStyle: 'medium' });
	});

	const detachedBy = $derived.by<string | null>(() => {
		const by = derivedFrom?.detached_by;
		if (!by) return null;
		return accountNames.get(by) ?? by;
	});

	// ── Rebuild from templates ────────────────────────────────────────
	// A custom role with provenance re-follows the templates it detached
	// from. The click confirms first — the custom rights, committed or
	// unsaved, are replaced by the merged template rights — then the
	// composition persists at once, exactly like a detach: a queued
	// rebuild would sit in the draft only to be discarded by the
	// unsaved-changes gate on the first navigation.
	async function handleRebuild() {
		if (derivedRefs.length === 0 || !selectedRoleId || !onsave) return;
		const refsText = derivedRefs.map((r) => templateLabels[r] ?? r).join(' + ');
		if (
			!(await confirm({
				title: m.rbac_rebuild_confirm_title(),
				message: m.rbac_rebuild_confirm_message({ templates: refsText }),
				confirmLabel: m.rbac_rebuild_confirm_button(),
				variant: 'danger'
			}))
		)
			return;
		saving = true;
		saveError = undefined;
		try {
			await onsave(selectedRoleId, { template_refs: [...derivedRefs] });
			resyncCommitted();
		} catch (err) {
			saveError = errorMessage(err);
		} finally {
			saving = false;
		}
	}

	let compareOpen = $state(false);

	// ── Save as template ──────────────────────────────────────────────
	let saveTemplateOpen = $state(false);

	// ── Role switching + persistence ───────────────────────────────────────
	const roleOpts = $derived(
		roleOptions(roles).map((o) => {
			const r = roles.find((role) => (role.data.name ?? '') === o.value);
			return r && (r.data.template_refs?.length ?? 0) > 0 ? { ...o, label: `${o.label} ◆` } : o;
		})
	);

	let pendingRoleId = $state('');
	$effect(() => {
		// Keep the picker in sync with external changes (URL deep-link, save →
		// host refresh, …). One-way: the picker's own selection flows through
		// `handleRoleChange`, not back through here.
		if (pendingRoleId !== selectedRoleId) pendingRoleId = selectedRoleId;
	});

	async function handleRoleChange(next: string) {
		if (next === selectedRoleId) return;
		if (
			dirty &&
			!(await confirm({
				title: m.admin_confirm_discard_title(),
				message: m.admin_confirm_discard_switch({
					current: humanizeRoleName(selectedRoleId),
					next: humanizeRoleName(next)
				}),
				confirmLabel: m.admin_discard_button(),
				variant: 'danger'
			}))
		) {
			// Revert the picker to the committed role.
			pendingRoleId = selectedRoleId;
			return;
		}
		selectedRoleId = next;
	}

	let saving = $state(false);
	let saveError = $state<string | undefined>(undefined);

	const saveLabel = $derived(localCustom ? m.rbac_save_as_custom() : m.common_save());

	async function save() {
		if (!selectedRoleId || saving || !onsave) return;
		saving = true;
		saveError = undefined;
		try {
			if (composed) {
				await onsave(selectedRoleId, { template_refs: workingRefs });
			} else {
				await onsave(selectedRoleId, {
					permissions: serialized,
					visible_tags: visibleTagsPatch(workingTags, committedTags)
				});
			}
			resyncCommitted();
		} catch (err) {
			saveError = errorMessage(err);
		} finally {
			saving = false;
		}
	}

	async function discard() {
		if (!dirty) return;
		if (
			!(await confirm({
				title: m.admin_confirm_discard_title(),
				message: m.admin_confirm_discard_message({ current: humanizeRoleName(selectedRoleId) }),
				confirmLabel: m.admin_discard_button(),
				variant: 'danger'
			}))
		)
			return;
		if (composed) {
			workingRefs = [...serverRefs];
			pendingCompose = false;
		} else {
			editorState = deepClone(committedState);
			workingTags = deepClone(committedTags);
			if (localCustom) {
				// Discarding the detach returns to the composed role.
				localCustom = false;
			}
		}
		saveError = undefined;
	}

	// ── Unsaved-edits gate ──────────────────────────────────────────────────
	const unsavedGate = () => dirty;
	$effect(() => {
		setUnsavedEditsGate(unsavedGate);
		return () => clearUnsavedEditsGate(unsavedGate);
	});

	// ── Membership + deletion ──────────────────────────────────────────────
	const memberCount = $derived(memberCountByRoleName?.get(selectedRoleId) ?? 0);
	const canDelete = $derived(
		Boolean(loadedRole) && memberCount === 0 && !saving && Boolean(ondelete)
	);
	const deleteTitle = $derived(
		memberCount > 0
			? m.admin_delete_disabled_title({ count: memberCount })
			: !loadedRole
				? m.admin_delete_pick_title()
				: m.admin_delete_title()
	);

	async function handleDelete() {
		if (!selectedRoleId || !ondelete) return;
		if (
			dirty &&
			!(await confirm({
				title: m.admin_confirm_discard_title(),
				message: m.admin_confirm_discard_delete({ current: humanizeRoleName(selectedRoleId) }),
				confirmLabel: m.admin_discard_button(),
				variant: 'danger'
			}))
		) {
			return;
		}
		if (
			!(await confirm({
				title: m.admin_confirm_delete_title({ name: humanizeRoleName(selectedRoleId) }),
				message: m.admin_confirm_delete_message(),
				confirmLabel: m.admin_confirm_delete_button(),
				variant: 'danger'
			}))
		)
			return;
		saveError = undefined;
		try {
			await ondelete(selectedRoleId);
		} catch (err) {
			saveError = errorMessage(err);
		}
	}

	// ── Powers strip ───────────────────────────────────────────────────────
	const connectivity = $derived(loadedRole?.connectivity ?? []);
	const assistantEnabled = $derived(connectivity.includes('assistant'));
	const budget = $derived(loadedRole?.assistant_token_budget ?? null);

	// ── Built-from chip removal diff (what narrows) ───────────────────────
	async function removeChip(name: string) {
		const label = templateLabels[name] ?? name;
		const remaining = workingRefs.filter((r) => r !== name);
		const currentMerged = mergeTemplates(templatesFor(workingRefs), workingRefs);
		const nextMerged = mergeTemplates(templatesFor(remaining), remaining);
		const diff = diffPermissionLines(nextMerged.permissions, currentMerged.permissions);
		const removedCount = diff.removed.length;
		if (
			!(await confirm({
				title: m.rbac_remove_chip_title({ name: label }),
				message:
					removedCount > 0
						? m.rbac_remove_chip_narrow_message({ count: removedCount })
						: m.rbac_remove_chip_message({ name: label }),
				confirmLabel: m.rbac_remove_chip_button(),
				variant: 'danger'
			}))
		)
			return;
		removeTemplateRef(name);
	}

	// Chip rights count for the strip.
	function rightsCountOf(name: string): number {
		return templateByName.get(name)?.permissions?.length ?? 0;
	}

	// ── Save-as-template handler ──────────────────────────────────────
	async function handleSaveTemplate(
		payload: { name: string; label: string; description: string; follow: boolean },
		right: { permissions: PermissionRaw[]; visible_tags: VisibleTagsMap }
	) {
		if (!onsavetemplate) return null;
		const err = await onsavetemplate(payload, right);
		// A follow write changes the server refs of the still-selected role,
		// so the switch effect does not run. Re-baseline from the refreshed
		// role (same pattern as save()), or the stale workingRefs hold a
		// false dirty flag and Save would send `template_refs: []` — it would
		// detach the role from the template it just started to follow. With
		// follow false the role did not change, and a reset would drop real
		// edits in progress.
		if (err === null && payload.follow) resyncCommitted();
		return err;
	}
</script>

<div class="rbac">
	<header class="rbac-head">
		<div class="rbac-role-bar">
			<div class="rbac-role-field">
				<div class="rbac-role-picker">
					<Select
						label={m.common_role()}
						placeholder={m.admin_role_placeholder()}
						options={roleOpts}
						value={pendingRoleId}
						onValueChange={handleRoleChange}
						disabled={saving}
					/>
				</div>
				{#if loadedRole}
					<span
						class="rbac-mode-badge"
						class:rbac-mode-composed={composed}
						class:rbac-mode-unsaved={!composed && (localCustom || pendingCompose)}
						title={composed
							? m.rbac_mode_composed_hint()
							: localCustom || pendingCompose
								? m.rbac_mode_unsaved_hint()
								: m.rbac_mode_custom_hint()}
					>
						{composed
							? m.rbac_mode_composed()
							: localCustom || pendingCompose
								? m.rbac_mode_custom_unsaved()
								: m.rbac_mode_custom()}
					</span>
				{/if}
				{#if loadedRole?.description}
					<span class="rbac-role-hint" title={loadedRole.description}>
						{loadedRole.description}
					</span>
				{/if}
			</div>

			<div class="rbac-role-actions">
				<Button variant="ghost" size="sm" onclick={() => onnew?.()} disabled={!onnew || saving}>
					{#snippet iconLeft()}<Plus size={14} stroke-width={2} />{/snippet}
					{m.admin_new_role()}
				</Button>
				{#if loadedRole}
					<span class="rbac-members" title={m.admin_members_aria({ count: memberCount })}>
						<span class="rbac-members-count">{memberCount}</span>
						<span class="rbac-members-label"
							>{memberCount === 1 ? m.admin_member_singular() : m.admin_member_plural()}</span
						>
						<!-- eslint-disable-next-line svelte/no-navigation-without-resolve -- assignmentsRoute arrives from the host page, which builds it with resolve(). -->
						<a class="rbac-members-link" href={assignmentsRoute}>{m.admin_manage_members()}</a>
					</span>
					<a
						class="rbac-role-open"
						href={resolve('/Configure/access/roles/[id]/details', {
							id: `iam.Roles.${selectedRoleId}`
						})}
						title={m.admin_details_aria()}
					>
						<ExternalLink size={13} stroke-width={2} aria-hidden="true" />
						{m.admin_details_link()}
					</a>
					<Button
						variant="primary"
						size="sm"
						onclick={save}
						disabled={!dirty || saving}
						loading={saving}
					>
						{saving ? m.common_saving() : saveLabel}
					</Button>
					<Button variant="ghost" size="sm" onclick={discard} disabled={!dirty || saving}>
						{m.admin_discard_button()}
					</Button>
					{#if !serverComposed && onsavetemplate}
						<Button
							variant="ghost"
							size="sm"
							onclick={() => (saveTemplateOpen = true)}
							disabled={saving}
							title={m.rbac_save_as_template_hint()}
						>
							{m.rbac_save_as_template()}
						</Button>
					{/if}
					<Button
						variant="danger"
						size="sm"
						onclick={handleDelete}
						disabled={!canDelete}
						title={deleteTitle}
					>
						{#snippet iconLeft()}<Trash2 size={14} stroke-width={2} />{/snippet}
						{m.common_delete()}
					</Button>
				{/if}
			</div>
		</div>

		{#if saveError}
			<p class="rbac-save-error" role="alert">{saveError}</p>
		{/if}

		{#if loadedRole}
			<div class="rbac-tags">
				<span class="rbac-tags-label" title={m.admin_connectivity_hint()}>
					{m.rbac_connectivity_label()}
				</span>
				{#each CONNECTIVITY_CHANNELS as channel (channel)}
					<span
						class="rbac-channel"
						class:rbac-channel-off={!connectivity.includes(channel)}
						title={connectivity.includes(channel)
							? m.admin_connectivity_channel_on()
							: m.admin_connectivity_channel_off()}
					>
						{channel}
					</span>
				{/each}
				{#if assistantEnabled}
					<span class="rbac-budget">
						{budget == null
							? m.admin_connectivity_budget_unlimited()
							: m.admin_connectivity_budget_tokens({ count: String(budget) })}
					</span>
				{/if}
			</div>
		{/if}

		<!-- Built-from strip (composed) -->
		{#if loadedRole && composed}
			<section class="rbac-strip" aria-label={m.rbac_built_from_aria()}>
				<span class="rbac-strip-label">{m.rbac_built_from()}</span>
				{#each workingRefs as ref (ref)}
					<span class="rbac-chip">
						<span
							class="rbac-chip-dot"
							style="background: {templateDotColor(ref)}"
							aria-hidden="true"
						></span>
						<span class="rbac-chip-label">{templateLabels[ref] ?? ref}</span>
						{#if !templatesUnavailable}
							<span class="rbac-chip-rights"
								>{m.rbac_chip_rights({ count: rightsCountOf(ref) })}</span
							>
						{/if}
						<button
							type="button"
							class="rbac-chip-remove"
							aria-label={m.rbac_chip_remove_aria({ name: templateLabels[ref] ?? ref })}
							onclick={() => removeChip(ref)}>×</button
						>
					</span>
				{/each}
				{#if !templatesUnavailable}
					<button type="button" class="rbac-chip-add" onclick={() => (pickerOpen = true)}>
						{m.rbac_add_template()}
					</button>
				{/if}
				<span class="rbac-strip-hint">{m.rbac_built_from_hint()}</span>
				<button type="button" class="rbac-detach-btn" onclick={handleDetach} disabled={saving}>
					{m.rbac_detach()}
				</button>
			</section>
		{/if}

		<!-- Provenance strip (custom, came from templates) -->
		{#if loadedRole && !composed && serverComposed === false && (derivedRefs.length > 0 || (derivedFrom?.refs?.length ?? 0) > 0)}
			<section class="rbac-strip rbac-strip-custom" aria-label={m.rbac_custom_aria()}>
				<span class="rbac-strip-label rbac-strip-label-dark">{m.rbac_custom_strip()}</span>
				<span class="rbac-strip-text">
					{m.rbac_derived_from({
						names: (derivedFrom?.refs ?? []).map((r) => templateLabels[r] ?? r).join(' + ')
					})}{detachedWhen ? m.rbac_detached_when({ when: detachedWhen }) : ''}{detachedBy
						? m.rbac_detached_by({ by: detachedBy })
						: ''}
				</span>
				{#if staleRefs.length > 0}
					<span class="rbac-stale">
						<TriangleAlert size={13} strokeWidth={2} aria-hidden="true" />
						{m.rbac_stale_warning({
							names: staleRefs.map((r) => templateLabels[r] ?? r).join(', ')
						})}
					</span>
					<button type="button" class="rbac-strip-action" onclick={() => (compareOpen = true)}>
						{m.rbac_compare()}
					</button>
				{/if}
				{#if derivedRefs.length > 0 && !templatesUnavailable}
					<button
						type="button"
						class="rbac-strip-action"
						onclick={handleRebuild}
						disabled={saving}
						title={m.rbac_rebuild_hint()}
					>
						{m.rbac_rebuild()}
					</button>
				{/if}
			</section>
		{/if}

		<!-- Build-from link (custom, no history) -->
		{#if loadedRole && !composed && (derivedFrom?.refs?.length ?? 0) === 0 && !templatesUnavailable}
			<section class="rbac-strip rbac-strip-custom" aria-label={m.rbac_custom_aria()}>
				<span class="rbac-strip-label rbac-strip-label-dark">{m.rbac_custom_strip()}</span>
				<button type="button" class="rbac-build-link" onclick={() => (pickerOpen = true)}>
					{m.rbac_build_from_templates()}
				</button>
			</section>
		{/if}

		<!-- The detach bar (composed, rights touch) -->
		{#if barOpen}
			<div class="rbac-bar" role="alert">
				<span class="rbac-bar-diamond" aria-hidden="true">◆</span>
				<p class="rbac-bar-text">
					<strong>{m.rbac_bar_title({ count: workingRefs.length })}</strong>
					{m.rbac_bar_body()}
				</p>
				<button type="button" class="rbac-bar-cancel" onclick={cancelDetachBar}>
					{m.common_cancel()}
				</button>
				<button type="button" class="rbac-bar-confirm" onclick={confirmDetachBar}>
					{m.rbac_make_custom()}
				</button>
			</div>
		{/if}
	</header>

	{#if !loadedRole}
		<p class="rbac-empty">{m.admin_empty()}</p>
	{:else if isWildcard}
		<div class="rbac-wildcard">
			{m.admin_wildcard_note()}
		</div>
	{:else if tree.length === 0}
		<p class="rbac-empty">{m.admin_no_doctypes()}</p>
	{:else}
		<RbacMatrix
			{tree}
			grants={displayState}
			origins={displayOrigins}
			tagOrigins={displayTagOrigins}
			visibleTags={displayTags}
			tagsEditable={!composed}
			showOrigins={composed}
			templateLabels={templateLabelsForMatrix}
			onSet={setScope}
			onSetBaselineTags={setBaselineTags}
			onSetDoctypeTags={setDoctypeTags}
			onInterceptEdit={composed ? interceptEdit : undefined}
			resetKey={selectedRoleId}
		/>
	{/if}
</div>

<TemplatePickerDrawer
	bind:open={pickerOpen}
	templates={[...templateByName.entries()].map(([name, content]) => ({
		name,
		label: templateLabels[name] ?? name,
		description: templates.find((t) => (t.data.name ?? '') === name)?.data.description ?? '',
		source: templates.find((t) => (t.data.name ?? '') === name)?.data.source ?? null,
		rightsCount: content.permissions?.length ?? 0,
		usedBy: roles.filter((r) => (r.data.template_refs ?? []).includes(name)).length,
		content
	}))}
	selected={workingRefs}
	currentPermissions={composed ? (merged?.permissions ?? []) : (loadedRole?.permissions ?? [])}
	onapply={(refs) => {
		if (composed) {
			workingRefs = refs;
		} else {
			workingRefs = refs;
			pendingCompose = refs.length > 0;
		}
	}}
/>

<TemplateCompareDialog
	bind:open={compareOpen}
	roleName={humanizeRoleName(selectedRoleId)}
	templates={templatesFor(derivedRefs)}
	refs={derivedRefs}
	rolePermissions={loadedRole?.permissions ?? []}
/>

{#if onsavetemplate}
	<NewTemplateDialog
		bind:open={saveTemplateOpen}
		allowFollow
		fromRoleLabel={humanizeRoleName(selectedRoleId)}
		existingNames={[...templateByName.keys()]}
		oncreate={async (name, label, description, follow) => {
			const err = await handleSaveTemplate(
				{ name, label, description, follow },
				{ permissions: serialized, visible_tags: workingTags }
			);
			return err;
		}}
	/>
{/if}

<style>
	.rbac {
		display: flex;
		flex-direction: column;
	}
	.rbac-head {
		display: flex;
		flex-direction: column;
		gap: 14px;
		margin-bottom: 16px;
	}
	.rbac-role-bar {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 12px;
	}
	.rbac-role-field {
		display: flex;
		align-items: center;
		gap: 10px;
		min-width: 0;
		flex: 1 1 340px;
	}
	.rbac-role-picker {
		width: min(300px, 100%);
	}
	.rbac-role-hint {
		font-size: 12.5px;
		color: var(--text-3);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
		max-width: 260px;
	}
	.rbac-mode-badge {
		flex: none;
		font-size: 12px;
		font-weight: 600;
		border-radius: var(--r-pill, 999px);
		padding: 3px 10px;
		white-space: nowrap;
	}
	.rbac-mode-composed {
		color: var(--accent-ink);
		background: var(--accent-weak);
		border: 1px solid color-mix(in srgb, var(--accent-ink) 30%, transparent);
	}
	.rbac-mode-badge:not(.rbac-mode-composed) {
		color: var(--text-2);
		background: var(--surface-2);
		border: 1px solid var(--border);
	}
	.rbac-mode-unsaved {
		font-style: italic;
	}
	.rbac-role-actions {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 8px;
		margin-left: auto;
	}
	.rbac-members {
		display: inline-flex;
		align-items: baseline;
		gap: 4px;
		font-size: 12.5px;
		color: var(--text-2);
		white-space: nowrap;
	}
	.rbac-members-count {
		font-weight: 700;
		color: var(--text);
	}
	.rbac-members-link {
		color: var(--accent-ink);
		font-weight: 600;
		text-decoration: none;
		margin-left: 2px;
	}
	.rbac-members-link:hover {
		text-decoration: underline;
	}
	.rbac-role-open {
		display: inline-flex;
		align-items: center;
		gap: 4px;
		font-size: 12.5px;
		color: var(--text-2);
		text-decoration: none;
		white-space: nowrap;
	}
	.rbac-role-open:hover {
		color: var(--text);
	}
	.rbac-save-error {
		margin: 0;
		font-size: 13px;
		color: var(--danger);
	}

	/* Powers strip (connectivity) */
	.rbac-tags {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 6px;
		font-family: var(--font-mono);
		font-size: 12.5px;
		color: var(--text-3);
	}
	.rbac-tags-label {
		margin-right: 6px;
	}
	.rbac-channel {
		background: var(--accent-weak);
		color: var(--accent-ink);
		border-radius: var(--r-sm, 6px);
		padding: 3px 8px;
	}
	.rbac-channel-off {
		background: var(--surface-2);
		color: var(--text-3);
		text-decoration: line-through;
	}
	.rbac-budget {
		font-family: var(--font-sans);
		margin-left: 10px;
	}

	/* Built-from / provenance strips */
	.rbac-strip {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 10px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		padding: 12px 16px;
	}
	.rbac-strip-label {
		font-size: 11.5px;
		font-weight: 700;
		letter-spacing: 0.06em;
		text-transform: uppercase;
		color: var(--accent-ink);
		white-space: nowrap;
	}
	.rbac-strip-label-dark {
		color: var(--text);
	}
	.rbac-strip-custom .rbac-strip-text {
		font-size: 13px;
		color: var(--text-2);
	}
	.rbac-strip-hint {
		flex: 1 1 240px;
		color: var(--text-3);
		font-size: 12.5px;
		text-align: right;
	}
	.rbac-chip {
		display: inline-flex;
		align-items: center;
		gap: 8px;
		border: 1px solid var(--border);
		background: var(--surface-2);
		border-radius: var(--r-pill, 999px);
		padding: 5px 8px 5px 12px;
		font-weight: 500;
		font-size: 13px;
		color: var(--text);
	}
	.rbac-chip-dot {
		width: 8px;
		height: 8px;
		border-radius: 50%;
		flex: none;
	}
	.rbac-chip-rights {
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
	}
	.rbac-chip-remove {
		border: none;
		background: none;
		color: var(--text-3);
		padding: 0 4px;
		font-size: 15px;
		line-height: 1;
		cursor: pointer;
		border-radius: 50%;
	}
	.rbac-chip-remove:hover {
		color: var(--danger);
	}
	.rbac-chip-add {
		border: 1px dashed var(--border-strong, var(--border));
		background: none;
		border-radius: var(--r-pill, 999px);
		padding: 5px 14px;
		font-weight: 600;
		font-size: 12.5px;
		color: var(--text-2);
		cursor: pointer;
	}
	.rbac-chip-add:hover {
		border-color: var(--accent);
		color: var(--accent-ink);
	}
	.rbac-detach-btn {
		border: 1px solid var(--border);
		background: var(--surface);
		border-radius: var(--r);
		padding: 6px 12px;
		font-size: 12.5px;
		color: var(--text-2);
		cursor: pointer;
		white-space: nowrap;
	}
	.rbac-detach-btn:hover {
		background: var(--surface-2);
		color: var(--text);
	}
	.rbac-detach-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}
	.rbac-stale {
		display: inline-flex;
		align-items: center;
		gap: 5px;
		font-size: 12.5px;
		font-weight: 600;
		color: var(--accent-ink);
	}
	.rbac-strip-action {
		border: 1px solid var(--border);
		background: var(--surface);
		border-radius: var(--r);
		padding: 5px 11px;
		font-size: 12.5px;
		color: var(--text-2);
		cursor: pointer;
		white-space: nowrap;
	}
	.rbac-strip-action:hover {
		background: var(--surface-2);
		color: var(--text);
	}
	.rbac-build-link {
		border: none;
		background: none;
		color: var(--accent-ink);
		font-weight: 600;
		font-size: 13px;
		cursor: pointer;
		padding: 2px 4px;
		text-decoration: underline;
		text-underline-offset: 3px;
	}

	/* The detach bar */
	.rbac-bar {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 14px;
		background: color-mix(in srgb, var(--accent-weak) 55%, var(--surface));
		border: 1px solid var(--accent);
		border-radius: var(--r-lg);
		padding: 12px 16px;
	}
	.rbac-bar-diamond {
		color: var(--accent-ink);
		font-size: 17px;
	}
	.rbac-bar-text {
		margin: 0;
		flex: 1 1 420px;
		line-height: 1.5;
		font-size: 13px;
		color: var(--text);
	}
	.rbac-bar-cancel {
		border: 1px solid var(--border-strong, var(--border));
		background: var(--surface);
		border-radius: var(--r);
		padding: 8px 14px;
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text-2);
		cursor: pointer;
	}
	.rbac-bar-cancel:hover {
		background: var(--surface-2);
	}
	.rbac-bar-confirm {
		border: none;
		background: var(--accent);
		color: var(--on-accent);
		border-radius: var(--r);
		padding: 8px 16px;
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}

	.rbac-wildcard {
		background: var(--accent-weak);
		color: var(--accent-ink);
		border-radius: var(--r);
		padding: 12px 16px;
		font-size: 13px;
	}
	.rbac-empty {
		font-size: 13px;
		color: var(--text-3);
		padding: 12px 0;
	}
</style>
