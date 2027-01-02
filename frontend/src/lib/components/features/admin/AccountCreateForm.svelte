<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { KeyRound, UserRound } from '@lucide/svelte';
	import Input from '$lib/components/primitives/forms/Input.svelte';
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import { roleDocIdToName, humanizeRoleName } from '$lib/authorization/roleMembership.js';
	import { apiFetch } from '$lib/session.svelte';
	import { apiErrorMessage } from '$lib/http.js';
	import { errorMessage, toBannerError } from '$lib/datasource/bannerError.js';
	import { createServiceAccount as createServiceAccountClient } from '$lib/iam/accountApiKeys.js';
	import type {
		CreateServiceAccountInput,
		CreatedServiceAccount
	} from '$lib/iam/accountApiKeys.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Account create form — the custom surface behind
	 * `/Configure/access/accounts/new`.
	 *
	 * One form creates either a person account (`iam.Account` without
	 * `service_account`) or a standalone service account (through
	 * `POST /Api/iam/service-accounts`). The kind selector switches the
	 * field set; the route owns navigation and the person document create,
	 * and both creation callbacks are injectable so stories exercise the
	 * form without a backend.
	 */

	/** The payload the form sends to `createPerson`. */
	export interface PersonAccountInput {
		email: string;
		name: string;
		organizational_unit?: string;
	}

	type AccountKind = 'person' | 'service';

	// Mirrors the `iam.Account.name` limit used by the credential panels.
	const NAME_MAX_LENGTH = 100;
	// Mirrors `IAM::ServiceAccounts::SERVICE_ID_MAX_LENGTH` on the backend.
	const SERVICE_ID_MAX_LENGTH = 40;
	const SERVICE_ID_PATTERN = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/;
	const RESERVED_SERVICE_ID_PREFIX = 'app-';
	// Mirrors the `iam.Account.email` pattern on the backend.
	const EMAIL_PATTERN = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;

	let {
		/** Creates a person account and returns its new document id. */
		createPerson,
		/** Creates a service account — defaults to the real endpoint client. */
		createServiceAccount = createServiceAccountClient,
		/** Role document ids offered in the picker. When omitted, `loadRoles` runs on demand. */
		roles = undefined as string[] | undefined,
		/** Role loader — defaults to the readable `iam.Roles` documents. */
		loadRoles = loadAssignableRoles,
		/** Called with the new account document id after a successful create. */
		oncreated,
		/** Called when the operator cancels. */
		oncancel
	}: {
		createPerson: (input: PersonAccountInput) => Promise<string>;
		createServiceAccount?: (input: CreateServiceAccountInput) => Promise<CreatedServiceAccount>;
		roles?: string[];
		loadRoles?: () => Promise<string[]>;
		oncreated?: (id: string) => void | Promise<void>;
		oncancel?: () => void | Promise<void>;
	} = $props();

	let kind = $state<AccountKind>('person');
	let email = $state('');
	let name = $state('');
	let organizationalUnit = $state('');
	let serviceId = $state('');
	let selectedRoles = $state<string[]>([]);

	let attempted = $state(false);
	let emailTouched = $state(false);
	let nameTouched = $state(false);
	let serviceIdTouched = $state(false);

	let submitError = $state<string | undefined>(undefined);
	let submitDetails = $state<string[]>([]);
	let submitting = $state(false);

	let loadedRoles = $state<string[] | null>(null);
	let rolesLoading = $state(false);
	let rolesLoadError = $state<string | undefined>(undefined);
	let roleLoadSeq = 0;

	function dedupeRoles(ids: string[]): string[] {
		return [...new Set(ids.filter((id): id is string => typeof id === 'string' && id.length > 0))];
	}

	const availableRoles = $derived(
		roles !== undefined ? dedupeRoles(roles) : dedupeRoles(loadedRoles ?? [])
	);

	async function loadAssignableRoles(): Promise<string[]> {
		const res = await apiFetch('/Api/iam/Roles?items=500');
		if (!res.ok) throw await apiErrorMessage(res, m.account_create_roles_error());
		const body = (await res.json()) as {
			data?: Array<{ meta?: { id?: unknown } }>;
		};
		return (body.data ?? [])
			.map((row) => row.meta?.id)
			.filter((id): id is string => typeof id === 'string');
	}

	async function refreshRoles() {
		if (roles !== undefined) return;
		const seq = ++roleLoadSeq;
		rolesLoading = true;
		rolesLoadError = undefined;
		try {
			const next = await loadRoles();
			if (seq === roleLoadSeq) loadedRoles = dedupeRoles(next);
		} catch (e) {
			if (seq === roleLoadSeq) {
				loadedRoles = [];
				rolesLoadError = errorMessage(e, m.account_create_roles_error());
			}
		} finally {
			if (seq === roleLoadSeq) rolesLoading = false;
		}
	}

	function selectKind(next: AccountKind) {
		if (kind === next) return;
		kind = next;
		attempted = false;
		submitError = undefined;
		submitDetails = [];
		if (next === 'service' && roles === undefined && loadedRoles === null && !rolesLoading) {
			void refreshRoles();
		}
	}

	const emailTrimmed = $derived(email.trim());
	const nameTrimmed = $derived(name.trim());
	const serviceIdTrimmed = $derived(serviceId.trim());
	const serviceIdPreview = $derived(serviceIdTrimmed || 'test-service');

	const emailError = $derived.by(() => {
		if (!(emailTouched || attempted)) return undefined;
		if (!emailTrimmed) return m.account_create_email_required();
		if (!EMAIL_PATTERN.test(emailTrimmed)) return m.account_create_email_invalid();
		return undefined;
	});

	const nameError = $derived(
		(nameTouched || attempted) && !nameTrimmed ? m.account_create_name_required() : undefined
	);

	const serviceIdError = $derived.by(() => {
		if (!(serviceIdTouched || attempted)) return undefined;
		if (!serviceIdTrimmed) return m.account_create_service_id_required();
		if (serviceIdTrimmed.length > SERVICE_ID_MAX_LENGTH) {
			return m.account_create_service_id_too_long({ max: SERVICE_ID_MAX_LENGTH });
		}
		if (serviceIdTrimmed.startsWith(RESERVED_SERVICE_ID_PREFIX)) {
			return m.account_create_service_id_reserved();
		}
		if (!SERVICE_ID_PATTERN.test(serviceIdTrimmed)) {
			return m.account_create_service_id_invalid();
		}
		return undefined;
	});

	const rolesError = $derived(
		attempted && kind === 'service' && selectedRoles.length === 0
			? m.account_create_roles_required()
			: undefined
	);

	const personValid = $derived(EMAIL_PATTERN.test(emailTrimmed) && nameTrimmed.length > 0);

	const serviceValid = $derived(
		serviceIdTrimmed.length > 0 &&
			serviceIdTrimmed.length <= SERVICE_ID_MAX_LENGTH &&
			!serviceIdTrimmed.startsWith(RESERVED_SERVICE_ID_PREFIX) &&
			SERVICE_ID_PATTERN.test(serviceIdTrimmed) &&
			nameTrimmed.length > 0 &&
			selectedRoles.length > 0
	);

	const canSubmit = $derived(kind === 'person' ? personValid : serviceValid);

	const submitLabel = $derived(
		submitting
			? m.common_creating()
			: kind === 'person'
				? m.account_create_submit_person()
				: m.account_create_submit_service()
	);

	const namePlaceholder = $derived(
		kind === 'person'
			? m.account_create_name_placeholder()
			: m.account_create_service_name_placeholder()
	);

	async function handleSubmit() {
		attempted = true;
		if (!canSubmit || submitting) return;
		submitting = true;
		submitError = undefined;
		submitDetails = [];
		const currentKind = kind;
		try {
			if (currentKind === 'person') {
				const input: PersonAccountInput = { email: emailTrimmed, name: nameTrimmed };
				const organizationalUnitTrimmed = organizationalUnit.trim();
				if (organizationalUnitTrimmed) {
					input.organizational_unit = organizationalUnitTrimmed;
				}
				const id = await createPerson(input);
				await oncreated?.(id);
			} else {
				const input: CreateServiceAccountInput = {
					id: serviceIdTrimmed,
					name: nameTrimmed,
					roles: [...selectedRoles]
				};
				const organizationalUnitTrimmed = organizationalUnit.trim();
				if (organizationalUnitTrimmed) {
					input.organizational_unit = organizationalUnitTrimmed;
				}
				const created = await createServiceAccount(input);
				await oncreated?.(created.id);
			}
		} catch (e) {
			const fallback =
				currentKind === 'person'
					? m.account_create_error_person()
					: m.account_create_error_service();
			const banner = toBannerError(e);
			submitError = banner.message || fallback;
			submitDetails = banner.details;
		} finally {
			submitting = false;
		}
	}

	async function handleCancel() {
		if (submitting) return;
		await oncancel?.();
	}
</script>

<form
	class="account-form"
	novalidate
	onsubmit={(e) => {
		e.preventDefault();
		void handleSubmit();
	}}
>
	<fieldset class="kind-field">
		<legend class="field-label">{m.account_create_kind_label()}</legend>
		<div class="kind-grid">
			<label class="kind-card" class:selected={kind === 'person'}>
				<input
					type="radio"
					name="account-kind"
					value="person"
					checked={kind === 'person'}
					aria-labelledby="account-kind-person-title"
					onchange={() => selectKind('person')}
				/>
				<span class="kind-icon" aria-hidden="true">
					<UserRound size={18} strokeWidth={1.8} />
				</span>
				<span class="kind-text">
					<span class="kind-title" id="account-kind-person-title">
						{m.account_create_kind_person()}
					</span>
					<span class="kind-helper">{m.account_create_kind_person_helper()}</span>
				</span>
			</label>

			<label class="kind-card" class:selected={kind === 'service'}>
				<input
					type="radio"
					name="account-kind"
					value="service"
					checked={kind === 'service'}
					aria-labelledby="account-kind-service-title"
					onchange={() => selectKind('service')}
				/>
				<span class="kind-icon" aria-hidden="true">
					<KeyRound size={18} strokeWidth={1.8} />
				</span>
				<span class="kind-text">
					<span class="kind-title" id="account-kind-service-title">
						{m.account_create_kind_service()}
					</span>
					<span class="kind-helper">{m.account_create_kind_service_helper()}</span>
				</span>
			</label>
		</div>
	</fieldset>

	<div class="fields">
		{#if kind === 'person'}
			<Input
				type="email"
				label={m.account_create_email()}
				placeholder={m.account_create_email_placeholder()}
				helper={m.account_create_email_helper()}
				error={emailError}
				bind:value={email}
				autocomplete="off"
				onblur={() => (emailTouched = true)}
			/>
		{:else}
			<Input
				label={m.account_create_service_id()}
				placeholder={m.account_create_service_id_placeholder()}
				helper={m.account_create_service_id_helper({ max: SERVICE_ID_MAX_LENGTH })}
				error={serviceIdError}
				bind:value={serviceId}
				maxlength={SERVICE_ID_MAX_LENGTH}
				autocomplete="off"
				onblur={() => (serviceIdTouched = true)}
			/>
			<p class="email-preview">
				{m.account_create_service_email_helper({ id: serviceIdPreview })}
			</p>
		{/if}

		<Input
			label={m.account_create_display_name()}
			placeholder={namePlaceholder}
			helper={m.account_create_display_name_helper({ max: NAME_MAX_LENGTH })}
			error={nameError}
			bind:value={name}
			maxlength={NAME_MAX_LENGTH}
			autocomplete="off"
			onblur={() => (nameTouched = true)}
		/>

		<Input
			label={m.account_create_organizational_unit()}
			placeholder={m.account_create_organizational_unit_placeholder()}
			helper={m.account_create_organizational_unit_helper()}
			bind:value={organizationalUnit}
			autocomplete="off"
		/>

		{#if kind === 'person'}
			<p class="kind-note">{m.account_create_person_pending_note()}</p>
		{:else}
			<fieldset class="roles-field">
				<legend class="field-label">{m.account_create_roles_label()}</legend>
				{#if rolesLoading}
					<p class="hint">{m.account_create_roles_loading()}</p>
				{:else if rolesLoadError}
					<p class="hint hint-error" role="alert">{rolesLoadError}</p>
				{:else if availableRoles.length === 0}
					<p class="hint">{m.account_create_roles_empty()}</p>
				{:else}
					<div class="role-list">
						{#each availableRoles as roleId (roleId)}
							<label class="role-option">
								<input type="checkbox" value={roleId} bind:group={selectedRoles} />
								<span>{humanizeRoleName(roleDocIdToName(roleId))}</span>
							</label>
						{/each}
					</div>
				{/if}
				{#if rolesError}
					<span class="field-err" role="alert">{rolesError}</span>
				{:else}
					<span class="hint">{m.account_create_roles_helper()}</span>
				{/if}
			</fieldset>
		{/if}
	</div>

	{#if submitError}
		<div class="form-alert">
			<AlertBanner message={submitError} details={submitDetails} />
		</div>
	{/if}

	<div class="actions">
		<Button type="button" variant="secondary" onclick={handleCancel} disabled={submitting}>
			{m.common_cancel()}
		</Button>
		<Button
			type="submit"
			variant="primary"
			loading={submitting}
			disabled={!canSubmit || submitting}
		>
			{submitLabel}
		</Button>
	</div>
</form>

<style>
	.account-form {
		display: flex;
		flex-direction: column;
		gap: 20px;
		max-width: 640px;
		padding: 24px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
	}

	.kind-field,
	.roles-field {
		display: flex;
		flex-direction: column;
		gap: 8px;
		border: none;
		margin: 0;
		padding: 0;
		min-width: 0;
	}

	.field-label {
		font-size: 12.5px;
		font-weight: 500;
		color: var(--text-2);
		padding: 0;
	}

	.kind-grid {
		display: grid;
		grid-template-columns: repeat(2, minmax(0, 1fr));
		gap: 10px;
	}

	.kind-card {
		position: relative;
		display: flex;
		align-items: flex-start;
		gap: 12px;
		padding: 14px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
		cursor: pointer;
		transition:
			border-color 0.12s,
			background 0.12s;
	}

	.kind-card:hover {
		border-color: var(--border-strong);
		background: var(--surface-2);
	}

	.kind-card.selected {
		border-color: var(--accent);
		background: var(--accent-weak);
	}

	.kind-card:has(input:focus-visible) {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	.kind-card input[type='radio'] {
		position: absolute;
		inset: 0;
		margin: 0;
		opacity: 0;
		cursor: pointer;
	}

	.kind-icon {
		display: grid;
		place-items: center;
		width: 34px;
		height: 34px;
		flex: none;
		border-radius: var(--r);
		background: var(--surface-2);
		color: var(--text-2);
	}

	.kind-card.selected .kind-icon {
		background: var(--surface);
		color: var(--accent-ink);
	}

	.kind-text {
		display: flex;
		flex-direction: column;
		gap: 3px;
		min-width: 0;
	}

	.kind-title {
		font-size: 13px;
		font-weight: 600;
		color: var(--text);
	}

	.kind-helper {
		font-size: 11.5px;
		line-height: 1.4;
		color: var(--text-3);
	}

	.fields {
		display: flex;
		flex-direction: column;
		gap: 16px;
	}

	.email-preview {
		margin: -8px 0 0;
		padding: 8px 10px;
		border-radius: var(--r);
		background: var(--surface-2);
		border: 1px solid var(--border);
		font-size: 11.5px;
		line-height: 1.45;
		color: var(--text-2);
	}

	.kind-note {
		margin: 0;
		font-size: 11.5px;
		line-height: 1.45;
		color: var(--text-3);
	}

	.role-list {
		display: flex;
		flex-direction: column;
		gap: 6px;
		max-height: 200px;
		overflow-y: auto;
		padding: 8px 10px;
		border: 1px solid var(--border);
		border-radius: var(--r);
		background: var(--surface);
	}

	.role-option {
		display: flex;
		align-items: center;
		gap: 8px;
		font-size: 13px;
		color: var(--text);
		cursor: pointer;
	}

	.role-option input {
		accent-color: var(--accent);
		cursor: pointer;
	}

	.hint {
		font-size: 11.5px;
		color: var(--text-3);
		margin: 0;
	}

	.hint-error,
	.field-err {
		font-size: 11.5px;
		color: var(--danger);
		margin: 0;
	}

	.form-alert {
		display: flex;
		flex-direction: column;
	}

	.form-alert :global(.alert-banner) {
		margin: 0;
	}

	.actions {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
		padding-top: 4px;
	}

	@media (max-width: 560px) {
		.kind-grid {
			grid-template-columns: 1fr;
		}
	}
</style>
