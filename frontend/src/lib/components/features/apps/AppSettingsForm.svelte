<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { useAppKeyStatus } from '$lib/app/appKeyStatus.svelte.js';
	import type { AppContent, AppHostingConfig } from '$lib/app/appTypes';
	import {
		buildSettingsPatch,
		settingsChangedSections,
		settingsDraftFromApp,
		type AppSettingsDraft,
		type SettingsSectionId
	} from '$lib/app/appSettings';
	import { deriveAutomaticOrigins } from '$lib/app/appHosting';
	import {
		validateHostname,
		validateOrigin,
		validateRedirectDomain,
		validateRedirectPath,
		DEFAULT_REDIRECT_PATH
	} from '$lib/app/appValidation';
	import Badge from '$lib/components/primitives/data/Badge.svelte';
	import CopyButton from '$lib/components/primitives/data/CopyButton.svelte';
	import RelativeTime from '$lib/components/primitives/data/RelativeTime.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import Field from '$lib/components/primitives/forms/Field.svelte';
	import Input from '$lib/components/primitives/forms/Input.svelte';
	import Select from '$lib/components/primitives/forms/Select.svelte';
	import StringListEditor from '$lib/components/primitives/forms/StringListEditor.svelte';
	import Toggle from '$lib/components/primitives/forms/Toggle.svelte';
	import ReferencePicker from '$lib/components/primitives/forms/ReferencePicker.svelte';
	import SecretRevealPanel from '$lib/components/features/settings/SecretRevealPanel.svelte';
	import Can from '$lib/components/primitives/surfaces/Can.svelte';
	import ChapterNav from '$lib/components/primitives/surfaces/ChapterNav.svelte';
	import {
		ExternalLink,
		Globe,
		KeyRound,
		Power,
		PowerOff,
		Route,
		Sparkles,
		Trash2,
		User,
		Users
	} from '@lucide/svelte';
	import { DocumentDataDriver } from '$lib/datasource/DocumentDriver.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * AppSettingsForm — the body of the app detail Settings tab. Every editable
	 * field shares one draft and one sticky save bar that sends one flat PATCH.
	 * Identity fields (display name, description), authentication, address,
	 * origins and redirects, launcher flags, and assistant settings all follow
	 * the same draft/discard/save contract.
	 *
	 * The form owns the draft state. The host page owns persistence through
	 * `onSave`, then invalidates the document cache. Automatic addresses from
	 * `app_hosting.domains` render as locked chips and are never stored in the
	 * custom lists. A backend (`confidential`) app also owns its service role
	 * and API key on this tab.
	 */

	let {
		app,
		appId,
		appHosting = [],
		ownerName = null,
		busy = false,
		driver = new DocumentDataDriver(''),
		onSave,
		onSetStatus,
		onDelete
	}: {
		/** The loaded app document content. The sync effect copies it into the draft. */
		app: AppContent;
		/** Bare app id. The API-key hook targets this app. */
		appId: string;
		/** Automatic address templates from the session. */
		appHosting?: AppHostingConfig;
		/** Resolved owner label, or null when unavailable. */
		ownerName?: string | null;
		/** True while the host persists a patch or runs a lifecycle action. */
		busy?: boolean;
		/** Data driver for the service-role picker — a mock in stories. */
		driver?: DataDriver;
		/** Persists one flat content patch. */
		onSave: (patch: Record<string, unknown>) => void | Promise<void>;
		/** Applies one lifecycle status transition from the Danger zone. */
		onSetStatus: (status: 'active' | 'disabled') => void | Promise<void>;
		/** Deletes the app. The page confirms and navigates back to the list. */
		onDelete: () => void;
	} = $props();

	// ── Editable draft ─────────────────────────────────────────────────

	let draft = $state<AppSettingsDraft>({
		name: '',
		description: '',
		clientType: 'public',
		serviceRoleId: '',
		redirectDomains: [],
		redirectPath: DEFAULT_REDIRECT_PATH,
		allowedOrigins: [],
		compatibleRoles: [],
		noLauncher: false,
		noAsset: false,
		host: '',
		assistantEnabled: false,
		assistantPrompt: ''
	});

	// Sync the draft when the loaded document changes (initial load and after
	// `invalidateAll()` following a save). Do NOT read any draft field inside
	// this effect — that would subscribe it to the user's keystrokes.
	$effect(() => {
		Object.assign(draft, settingsDraftFromApp(app, appHosting));
	});

	// ── Derived state ──────────────────────────────────────────────────

	const isConfidential = $derived(draft.clientType === 'confidential');
	const automaticOrigins = $derived(
		draft.noAsset ? [] : deriveAutomaticOrigins(appHosting, app.slug)
	);
	const patch = $derived(buildSettingsPatch(app, draft, appHosting));
	const changedSections = $derived(settingsChangedSections(patch));
	const dirty = $derived(changedSections.length > 0);
	const ownerLabel = $derived(ownerName ?? app.owner_id ?? null);
	const serving = $derived(
		(app.status ?? 'draft') === 'active' &&
			Boolean(app.active_deployment) &&
			!app.no_asset &&
			appHosting.length > 0
	);
	const primaryTemplate = $derived(appHosting[0]?.host_pattern ?? null);
	const statusLabel = $derived(
		(app.status ?? 'draft') === 'active'
			? m.configure_apps_status_active()
			: (app.status ?? 'draft') === 'disabled'
				? m.configure_apps_status_disabled()
				: m.configure_apps_status_draft()
	);

	function sectionLabel(id: SettingsSectionId): string {
		switch (id) {
			case 'identity':
				return m.configure_apps_section_identity();
			case 'authentication':
				return m.configure_apps_section_authentication();
			case 'address':
				return m.configure_apps_section_address();
			case 'origins':
				return m.configure_apps_section_origins();
			case 'launcher':
				return m.configure_apps_section_launcher();
			case 'assistant':
				return m.configure_apps_section_assistant();
		}
	}

	function sectionModified(id: SettingsSectionId): boolean {
		return changedSections.includes(id);
	}

	const unsavedLabel = $derived(
		changedSections.length === 1
			? m.configure_apps_unsaved_one()
			: m.configure_apps_unsaved_many({ count: changedSections.length })
	);

	let activeSection = $state('identity');
	const chapters = $derived([
		{ id: 'identity', label: m.configure_apps_section_identity(), icon: User },
		{ id: 'authentication', label: m.configure_apps_section_authentication(), icon: KeyRound },
		{ id: 'address', label: m.configure_apps_section_address(), icon: Globe },
		{ id: 'origins', label: m.configure_apps_section_origins(), icon: Route },
		{ id: 'launcher', label: m.configure_apps_section_launcher(), icon: Users },
		{ id: 'assistant', label: m.configure_apps_section_assistant(), icon: Sparkles },
		{ id: 'danger', label: m.configure_apps_section_danger(), icon: Trash2 }
	]);

	function navigateSection(id: string): void {
		activeSection = id;
		document.getElementById(id)?.scrollIntoView({ behavior: 'smooth', block: 'start' });
	}

	// ── Validation ─────────────────────────────────────────────────────

	let nameError = $state<string | null>(null);
	let hostError = $state<string | null>(null);
	let redirectPathError = $state<string | null>(null);
	let redirectDomainsError = $state<string | null>(null);
	let allowedOriginsError = $state<string | null>(null);

	function listError(values: string[], validator: (value: string) => string | null): string | null {
		for (const value of values) {
			const message = validator(value);
			if (message) return `${value}: ${message}`;
		}
		return null;
	}

	function clearErrors(): void {
		nameError = null;
		hostError = null;
		redirectPathError = null;
		redirectDomainsError = null;
		allowedOriginsError = null;
	}

	function validateDraft(): boolean {
		clearErrors();
		if (!draft.name.trim()) nameError = m.configure_apps_name_required();
		if (!draft.noAsset && draft.host.trim() !== '') {
			hostError = validateHostname(draft.host);
		}
		redirectPathError = validateRedirectPath(draft.redirectPath);
		redirectDomainsError = listError(draft.redirectDomains, validateRedirectDomain);
		allowedOriginsError = listError(draft.allowedOrigins, validateOrigin);
		return (
			!nameError &&
			!hostError &&
			!redirectPathError &&
			!redirectDomainsError &&
			!allowedOriginsError
		);
	}

	async function save(): Promise<void> {
		if (!validateDraft()) return;
		const next = buildSettingsPatch(app, draft, appHosting);
		if (Object.keys(next).length === 0) return;
		await onSave(next);
	}

	function discard(): void {
		Object.assign(draft, settingsDraftFromApp(app, appHosting));
		clearErrors();
	}

	function onNoAssetChange(checked: boolean): void {
		if (checked) {
			draft.host = '';
			hostError = null;
		}
	}

	function roleValidator(v: string): string | null {
		if (!v.includes('.')) return 'Role ids are qualified (e.g. iam.Roles.admin).';
		return null;
	}

	// ── API key (backend apps) ─────────────────────────────────────────

	// Follow the draft, not the loaded document: the client-type Select writes
	// `draft.clientType`, while `app.client_type` only updates when the route
	// load re-runs after a save. Reading the document here would hide the key
	// controls until a reload — the section must appear the moment the
	// operator flips the select. The backend gate is unchanged: issuance still
	// refuses until `service_role_id` is set (the same tab owns it).
	let roleConnectivity = $state<string[] | undefined>(undefined);
	let roleLoadSeq = 0;
	$effect(() => {
		const roleId = draft.serviceRoleId;
		const activeDriver = driver;
		if (!roleId) {
			roleLoadSeq += 1;
			roleConnectivity = undefined;
			return;
		}
		const my = ++roleLoadSeq;
		activeDriver
			.domain('iam')
			.doctype('Roles')
			.doc(roleId)
			.show()
			.then((res) => {
				if (my !== roleLoadSeq) return;
				const channels = res?.data?.connectivity;
				roleConnectivity = Array.isArray(channels)
					? channels.filter((c): c is string => typeof c === 'string')
					: [];
			})
			.catch(() => {
				if (my !== roleLoadSeq) return;
				roleConnectivity = undefined;
			});
	});

	const roleMissingApi = $derived(
		Boolean(isConfidential && draft.serviceRoleId) &&
			roleConnectivity !== undefined &&
			!roleConnectivity.includes('api')
	);

	const appKey = useAppKeyStatus(() => appId);
	let revealedKey = $state<string | null>(null);

	$effect(() => {
		if (isConfidential) void appKey.refresh();
	});

	async function generateKey(): Promise<void> {
		const issued = await appKey.issue();
		if (issued) revealedKey = issued.key;
	}

	async function regenerateKey(): Promise<void> {
		if (!window.confirm(m.configure_apps_regenerate_confirm())) return;
		await generateKey();
	}

	async function revokeKey(): Promise<void> {
		if (!window.confirm(m.configure_apps_revoke_confirm())) return;
		const revoked = await appKey.revoke();
		if (revoked) revealedKey = null;
	}
</script>

<div class="settings-grid">
	<aside class="settings-nav">
		<ChapterNav
			{chapters}
			activeId={activeSection}
			onNavigate={navigateSection}
			label={m.configure_apps_settings_sections_aria()}
		/>
	</aside>

	<div class="settings-body">
		<!-- Identity -->
		<section class="block" id="identity" aria-labelledby="s-id">
			<div class="section-head">
				<h2 id="s-id">
					{m.configure_apps_section_identity()}
					{#if sectionModified('identity')}
						<span class="modified">{m.configure_apps_modified()}</span>
					{/if}
				</h2>
			</div>
			<div class="section-body">
				<Input
					label={m.configure_domains_display_name_label()}
					bind:value={draft.name}
					error={nameError ?? undefined}
					oninput={() => (nameError = null)}
				/>
				<div class="field-pair">
					<Input
						label={m.configure_apps_slug_label()}
						value={app.slug}
						readonly
						helper={m.configure_apps_slug_helper()}
					/>
					<Input
						label={m.configure_apps_client_id_label()}
						value={app.client_id ?? ''}
						readonly
						helper={m.configure_apps_client_id_helper()}
					>
						{#snippet iconRight()}
							{#if app.client_id}
								<CopyButton
									value={app.client_id}
									iconOnly
									size="sm"
									title={m.configure_apps_copy_client_id_aria()}
								/>
							{/if}
						{/snippet}
					</Input>
				</div>
				<Field label={m.common_description()} id="app-description" forId="app-description">
					{#snippet children(meta)}
						<textarea
							id="app-description"
							class="textarea"
							bind:value={draft.description}
							rows="3"
							aria-describedby={meta.describedBy}></textarea>
					{/snippet}
				</Field>
				<div class="readonly-line">
					<span class="field-label">{m.configure_apps_owner_label()}</span>
					<span class="mono">{ownerLabel ?? '—'}</span>
				</div>
			</div>
		</section>

		<!-- Authentication -->
		<section class="block" id="authentication" aria-labelledby="s-auth">
			<div class="section-head">
				<div>
					<h2 id="s-auth">
						{m.configure_apps_section_authentication()}
						{#if sectionModified('authentication')}
							<span class="modified">{m.configure_apps_modified()}</span>
						{/if}
					</h2>
					<p class="section-sub">{m.configure_apps_authentication_helper()}</p>
				</div>
			</div>
			<div class="section-body">
				<Select
					label={m.configure_apps_client_type_label()}
					value={draft.clientType}
					searchable={false}
					options={[
						{ value: 'public', label: m.configure_apps_client_public() },
						{ value: 'confidential', label: m.configure_apps_client_confidential() }
					]}
					onValueChange={(v) => (draft.clientType = (v as AppContent['client_type']) ?? 'public')}
					helper={m.configure_apps_client_helper()}
				/>

				{#if isConfidential}
					<div class="subsection">
						<h3>{m.configure_apps_service_identity_title()}</h3>
						<ReferencePicker
							label={m.configure_apps_service_role_label()}
							bind:value={draft.serviceRoleId}
							doctype="iam.Roles"
							{driver}
							placeholder={m.configure_apps_service_role_placeholder()}
							helper={m.configure_apps_service_role_helper()}
						/>
						{#if roleMissingApi}
							<p class="role-gap" role="status">{m.configure_apps_role_no_api_channel()}</p>
						{/if}
					</div>

					<div class="subsection">
						<h3>{m.configure_apps_apikey_title()}</h3>
						{#if revealedKey}
							<SecretRevealPanel secret={revealedKey}>
								<Button variant="ghost" size="sm" onclick={() => (revealedKey = null)}
									>{m.common_done()}</Button
								>
							</SecretRevealPanel>
						{:else}
							<div class="key-row">
								<div class="key-status">
									{#if !app.service_role_id}
										<span class="key-muted">{m.configure_apps_key_needs_role()}</span>
									{:else if appKey.loading}
										<span class="key-muted">{m.common_loading()}</span>
									{:else if appKey.status?.active}
										<div class="key-line">
											<span class="key-label">{m.configure_apps_key_label()}</span>
											<code class="mono">{appKey.status.display_prefix}…</code>
										</div>
										<div class="key-line">
											<span class="key-label">{m.common_role()}</span>
											<code class="mono">{appKey.status.role_id}</code>
										</div>
										<div class="key-line">
											<span class="key-label">{m.common_created()}</span>
											<RelativeTime date={appKey.status.created_at} />
										</div>
										<div class="key-line">
											<span class="key-label">{m.apikeys_last_used_label()}</span>
											{#if appKey.status.last_used_at}
												<RelativeTime date={appKey.status.last_used_at} />
											{:else}
												<span class="key-muted">{m.apikeys_never_label()}</span>
											{/if}
										</div>
									{:else}
										<span class="key-muted">{m.configure_apps_no_key()}</span>
									{/if}
								</div>
								<Can doctype="app.App" action="update">
									<div class="key-actions">
										{#if appKey.status?.active}
											<Button
												variant="ghost"
												size="sm"
												disabled={appKey.issuing || appKey.revoking}
												onclick={regenerateKey}
											>
												{appKey.issuing
													? m.configure_apps_generating()
													: m.configure_apps_regenerate()}
											</Button>
											<Button
												variant="danger"
												size="sm"
												disabled={appKey.issuing || appKey.revoking}
												onclick={revokeKey}
											>
												{appKey.revoking ? m.apikeys_revoking_button() : m.apikeys_revoke_button()}
											</Button>
										{:else}
											<Button
												variant="primary"
												size="sm"
												disabled={appKey.issuing || !app.service_role_id}
												onclick={generateKey}
											>
												{appKey.issuing
													? m.configure_apps_generating()
													: m.configure_apps_generate_key()}
											</Button>
										{/if}
									</div>
								</Can>
							</div>
						{/if}
						{#if appKey.error}
							<p class="key-error" role="alert">{appKey.error}</p>
						{/if}
					</div>
				{/if}
			</div>
		</section>

		<!-- Address -->
		<section class="block" id="address" aria-labelledby="s-address">
			<div class="section-head">
				<div>
					<h2 id="s-address">
						{m.configure_apps_section_address()}
						{#if sectionModified('address')}
							<span class="modified">{m.configure_apps_modified()}</span>
						{/if}
					</h2>
					<p class="section-sub">{m.configure_apps_address_helper()}</p>
				</div>
				<Badge variant={serving ? 'ok' : 'neutral'} size="sm">
					{serving ? m.configure_apps_serving_badge() : statusLabel}
				</Badge>
			</div>
			<div class="section-body">
				{#if automaticOrigins.length > 0}
					<div class="address-label-row">
						<span class="field-label">{m.configure_apps_default_address_label()}</span>
						<Badge variant="ok" size="sm">{m.configure_apps_always_on()}</Badge>
					</div>
					{#each automaticOrigins as origin (origin)}
						<div class="address-row">
							<code class="address mono">{origin}</code>
							<CopyButton
								value={origin}
								iconOnly
								size="sm"
								title={m.configure_apps_copy_signin_aria()}
							/>
							<Button
								variant="secondary"
								size="sm"
								href={origin}
								target="_blank"
								rel="noopener noreferrer"
								aria-label={m.configure_apps_open_app()}
								title={m.configure_apps_open_app()}
							>
								{#snippet iconLeft()}<ExternalLink
										size={14}
										strokeWidth={2}
										aria-hidden="true"
									/>{/snippet}
							</Button>
						</div>
					{/each}
					{#if primaryTemplate}
						<p class="helper">
							{m.configure_apps_default_address_helper({ pattern: primaryTemplate })}
						</p>
					{/if}
				{:else}
					<p class="helper">{m.configure_apps_no_auto_address()}</p>
				{/if}

				<hr />

				<label class="field-label" for="app-host">
					{m.configure_apps_host_label()}
					<span class="optional">· {m.configure_apps_optional_tier()}</span>
				</label>
				<p class="helper">{m.configure_apps_custom_host_desc()}</p>
				<Input
					id="app-host"
					bind:value={draft.host}
					prefix="https://"
					placeholder={m.configure_apps_host_placeholder()}
					disabled={draft.noAsset}
					error={hostError ?? undefined}
					helper={draft.noAsset
						? m.configure_apps_host_helper_no_asset()
						: m.configure_apps_host_helper()}
					oninput={() => (hostError = null)}
				/>
			</div>
		</section>

		<!-- Origins & redirects -->
		<section class="block" id="origins" aria-labelledby="s-origins">
			<div class="section-head">
				<div>
					<h2 id="s-origins">
						{m.configure_apps_section_origins()}
						{#if sectionModified('origins')}
							<span class="modified">{m.configure_apps_modified()}</span>
						{/if}
					</h2>
					<p class="section-sub">{m.configure_apps_origins_section_helper()}</p>
				</div>
			</div>
			<div class="section-body">
				<StringListEditor
					bind:values={draft.redirectDomains}
					label={m.configure_apps_redirect_domains_label()}
					placeholder={m.configure_apps_redirect_domains_placeholder()}
					validator={validateRedirectDomain}
					helper={m.configure_apps_redirect_domains_helper()}
					error={redirectDomainsError ?? undefined}
					lockedValues={automaticOrigins}
					lockedLabel={m.configure_apps_auto_badge()}
					lockedTitle={m.configure_apps_origin_auto_title()}
					copyable
					mono
				/>
				<div>
					<Input
						label={m.configure_apps_redirect_path_label()}
						bind:value={draft.redirectPath}
						placeholder={DEFAULT_REDIRECT_PATH}
						helper={m.configure_apps_redirect_path_short_helper()}
						error={redirectPathError ?? undefined}
						oninput={() => (redirectPathError = null)}
					/>
					<p class="helper mono">
						{m.configure_apps_callback_url_preview({
							path: draft.redirectPath || DEFAULT_REDIRECT_PATH
						})}
					</p>
				</div>
				<StringListEditor
					bind:values={draft.allowedOrigins}
					label={m.configure_apps_allowed_origins_label()}
					placeholder={m.configure_apps_allowed_origins_placeholder()}
					validator={validateOrigin}
					helper={m.configure_apps_origins_helper()}
					error={allowedOriginsError ?? undefined}
					lockedValues={automaticOrigins}
					lockedLabel={m.configure_apps_auto_badge()}
					lockedTitle={m.configure_apps_origin_auto_title()}
					copyable
					mono
				/>
			</div>
		</section>

		<!-- Launcher & roles -->
		<section class="block" id="launcher" aria-labelledby="s-launcher">
			<div class="section-head">
				<div>
					<h2 id="s-launcher">
						{m.configure_apps_section_launcher()}
						{#if sectionModified('launcher')}
							<span class="modified">{m.configure_apps_modified()}</span>
						{/if}
					</h2>
					<p class="section-sub">{m.configure_apps_launcher_helper()}</p>
				</div>
			</div>
			<div class="section-body">
				<StringListEditor
					bind:values={draft.compatibleRoles}
					label={m.configure_apps_compatible_roles_title()}
					placeholder="iam.Roles.admin"
					validator={roleValidator}
					helper={m.configure_apps_role_ids_helper()}
					mono
				/>
				<div class="flag-row">
					<div class="flag-text">
						<Toggle bind:checked={draft.noLauncher} label={m.configure_apps_no_launcher_label()} />
						<p class="helper">{m.configure_apps_no_launcher_helper()}</p>
					</div>
				</div>
				<div class="flag-row">
					<div class="flag-text">
						<Toggle
							bind:checked={draft.noAsset}
							label={m.configure_apps_no_asset_label()}
							onchange={onNoAssetChange}
						/>
						<p class="helper">{m.configure_apps_no_asset_helper()}</p>
					</div>
				</div>
			</div>
		</section>

		<!-- Assistant -->
		<Can doctype="app.App" action="update">
			<section class="block" id="assistant" aria-labelledby="s-assistant">
				<div class="section-head">
					<div>
						<h2 id="s-assistant">
							{m.configure_apps_section_assistant()}
							{#if sectionModified('assistant')}
								<span class="modified">{m.configure_apps_modified()}</span>
							{/if}
						</h2>
						<p class="section-sub">{m.configure_apps_assistant_helper()}</p>
					</div>
					<Toggle
						checked={draft.assistantEnabled}
						onchange={(checked) => (draft.assistantEnabled = checked)}
						aria-label={m.configure_apps_assistant_enable_label()}
					/>
				</div>
				<div class="section-body">
					<Field
						label={m.configure_apps_assistant_prompt_label()}
						helper={m.configure_apps_assistant_prompt_helper()}
						id="app-assistant-prompt"
						forId="app-assistant-prompt"
					>
						{#snippet children(meta)}
							<textarea
								id="app-assistant-prompt"
								class="textarea"
								bind:value={draft.assistantPrompt}
								rows="5"
								placeholder={m.configure_apps_assistant_prompt_placeholder()}
								aria-describedby={meta.describedBy}></textarea>
						{/snippet}
					</Field>
				</div>
			</section>
		</Can>

		<!-- Danger zone -->
		<section class="block danger" id="danger" aria-labelledby="s-danger">
			<div class="section-head">
				<div>
					<h2 id="s-danger">{m.configure_apps_section_danger()}</h2>
					<p class="section-sub">{m.configure_apps_danger_helper()}</p>
				</div>
			</div>
			<div class="section-body">
				<div class="danger-row">
					<div class="danger-copy">
						<span class="danger-title">{m.configure_apps_disable_app_button()}</span>
						<span class="helper">{m.configure_apps_disable_app_desc()}</span>
					</div>
					{#if (app.status ?? 'draft') === 'active'}
						<Can doctype="app.App" action="update">
							<Button
								variant="secondary"
								size="sm"
								disabled={busy}
								onclick={() => onSetStatus('disabled')}
							>
								{#snippet iconLeft()}<PowerOff
										size={13}
										strokeWidth={2}
										aria-hidden="true"
									/>{/snippet}
								{m.configure_apps_disable()}
							</Button>
						</Can>
					{:else}
						<Can doctype="app.App" action="update">
							<Button
								variant="secondary"
								size="sm"
								disabled={busy}
								onclick={() => onSetStatus('active')}
							>
								{#snippet iconLeft()}<Power
										size={13}
										strokeWidth={2}
										aria-hidden="true"
									/>{/snippet}
								{(app.status ?? 'draft') === 'draft'
									? m.configure_apps_activate()
									: m.configure_apps_reenable()}
							</Button>
						</Can>
					{/if}
				</div>
				<div class="danger-row">
					<div class="danger-copy">
						<span class="danger-title">{m.configure_apps_delete_button()}</span>
						<span class="helper">{m.configure_apps_delete_app_desc()}</span>
					</div>
					<Can doctype="app.App" action="delete">
						<Button variant="danger" size="sm" disabled={busy} onclick={onDelete}>
							{#snippet iconLeft()}<Trash2 size={13} strokeWidth={2} aria-hidden="true" />{/snippet}
							{m.configure_apps_delete_button()}
						</Button>
					</Can>
				</div>
			</div>
		</section>
	</div>
</div>

{#if dirty}
	<div class="save-bar" role="region" aria-label={unsavedLabel}>
		<span class="save-dot" aria-hidden="true"></span>
		<span class="save-text">
			<strong>{unsavedLabel}</strong>
			<span class="save-sections">· {changedSections.map(sectionLabel).join(', ')}</span>
		</span>
		<Button variant="secondary" size="sm" disabled={busy} onclick={discard}>
			{m.configure_apps_discard()}
		</Button>
		<Can doctype="app.App" action="update">
			<Button variant="primary" size="sm" disabled={busy} onclick={save}>
				{busy ? m.configure_apps_saving_changes() : m.configure_apps_save_changes()}
			</Button>
		</Can>
	</div>
{/if}

<style>
	.settings-grid {
		display: flex;
		flex-wrap: wrap;
		gap: 32px;
		align-items: flex-start;
	}

	.settings-nav {
		flex: 1 1 180px;
		max-width: 220px;
		min-width: 160px;
	}

	.settings-body {
		flex: 999 1 560px;
		min-width: 0;
		display: flex;
		flex-direction: column;
		gap: 24px;
	}

	section.block {
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: 16px;
		min-width: 0;
		scroll-margin-top: 24px;
	}

	section.block.danger {
		border-color: color-mix(in srgb, var(--danger) 35%, var(--border));
	}

	.section-head {
		display: flex;
		justify-content: space-between;
		align-items: flex-start;
		gap: 12px;
		flex-wrap: wrap;
		padding: 20px 24px 0;
	}

	.section-head h2 {
		margin: 0;
		font-family: var(--font-display);
		font-size: 15px;
		font-weight: 600;
		color: var(--text);
		display: flex;
		gap: 8px;
		align-items: center;
		flex-wrap: wrap;
	}

	.danger .section-head h2 {
		color: var(--danger);
	}

	.section-sub {
		margin: 4px 0 0;
		color: var(--text-3);
		font-size: 13px;
	}

	.section-body {
		padding: 16px 24px 24px;
		display: flex;
		flex-direction: column;
		gap: 16px;
	}

	.field-pair {
		display: grid;
		grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
		gap: 16px;
	}

	.field-label {
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text-2);
	}

	.optional {
		font-weight: 400;
		color: var(--text-3);
	}

	.helper {
		margin: 0;
		font-size: 12px;
		color: var(--text-3);
		line-height: 1.5;
	}

	.textarea {
		width: 100%;
		box-sizing: border-box;
		padding: 10px 12px;
		border-radius: var(--r);
		border: 1px solid var(--border);
		background: var(--surface);
		color: var(--text);
		font: inherit;
		font-size: 13px;
		resize: vertical;
	}

	.textarea:focus {
		outline: none;
		border-color: var(--accent);
		box-shadow: 0 0 0 3px var(--accent-weak);
	}

	.readonly-line {
		display: flex;
		gap: 12px;
		align-items: center;
		flex-wrap: wrap;
	}

	.mono {
		font-family: var(--font-mono);
		font-size: 12.5px;
	}

	.modified {
		display: inline-flex;
		align-items: center;
		gap: 5px;
		font-size: 12px;
		font-weight: 500;
		color: var(--warn);
	}

	.modified::before {
		content: '';
		width: 6px;
		height: 6px;
		border-radius: 50%;
		background: var(--accent);
	}

	.subsection {
		display: flex;
		flex-direction: column;
		gap: 10px;
		padding-top: 16px;
		border-top: 1px solid var(--border);
	}

	.subsection h3 {
		margin: 0;
		font-size: 13px;
		font-weight: 600;
		color: var(--text-2);
	}

	.role-gap {
		margin: 0;
		padding: 8px 10px;
		font-size: 12.5px;
		color: var(--warn);
		background: var(--warn-weak);
		border: 1px solid var(--warn);
		border-radius: var(--r-sm);
	}

	.address-label-row {
		display: flex;
		gap: 8px;
		align-items: center;
		flex-wrap: wrap;
	}

	.address-row {
		display: flex;
		gap: 8px;
		align-items: center;
		padding: 7px 8px 7px 14px;
		border-radius: 12px;
		background: var(--surface-2);
		border: 1px solid var(--border);
		flex-wrap: wrap;
	}

	.address {
		flex: 1 1 220px;
		min-width: 0;
		font-size: 13px;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	hr {
		border: none;
		height: 1px;
		background: var(--border);
		margin: 4px 0;
		width: 100%;
	}

	.flag-row {
		display: flex;
		justify-content: space-between;
		gap: 16px;
		padding: 12px 0;
		border-bottom: 1px solid var(--border);
	}

	.flag-row:last-child {
		border-bottom: none;
		padding-bottom: 0;
	}

	.flag-text {
		display: flex;
		flex-direction: column;
		gap: 4px;
	}

	.danger-row {
		display: flex;
		gap: 16px;
		align-items: center;
		justify-content: space-between;
		flex-wrap: wrap;
		padding: 12px 0;
		border-bottom: 1px solid color-mix(in srgb, var(--danger) 18%, var(--border));
	}

	.danger-row:last-child {
		border-bottom: none;
		padding-bottom: 0;
	}

	.danger-copy {
		flex: 1 1 240px;
		display: flex;
		flex-direction: column;
		gap: 2px;
	}

	.danger-title {
		font-size: 13px;
		font-weight: 500;
		color: var(--text);
	}

	.key-row {
		display: flex;
		gap: 12px;
		align-items: flex-start;
		justify-content: space-between;
		flex-wrap: wrap;
	}

	.key-status {
		display: flex;
		flex-direction: column;
		gap: 5px;
		font-size: 13px;
		min-width: 0;
	}

	.key-line {
		display: flex;
		gap: 8px;
		align-items: baseline;
		flex-wrap: wrap;
	}

	.key-label {
		font-size: 11.5px;
		color: var(--text-3);
		min-width: 76px;
	}

	.key-muted {
		font-size: 12.5px;
		color: var(--text-3);
	}

	.key-actions {
		display: inline-flex;
		gap: 6px;
		align-items: center;
		flex-wrap: wrap;
	}

	.key-error {
		margin: 0;
		font-size: 12.5px;
		color: var(--danger);
	}

	.save-bar {
		position: sticky;
		bottom: 24px;
		z-index: 5;
		margin-top: 24px;
		display: flex;
		align-items: center;
		gap: 12px;
		flex-wrap: wrap;
		padding: 10px 10px 10px 20px;
		border-radius: 14px;
		background: var(--text);
		color: var(--surface);
		box-shadow: var(--sh-2);
	}

	.save-dot {
		width: 8px;
		height: 8px;
		border-radius: 50%;
		background: var(--accent);
		flex-shrink: 0;
	}

	.save-text {
		flex: 1 1 220px;
		font-size: 13px;
	}

	.save-sections {
		opacity: 0.72;
	}

	@media (max-width: 860px) {
		.settings-nav {
			max-width: none;
			flex-basis: 100%;
		}
	}
</style>
