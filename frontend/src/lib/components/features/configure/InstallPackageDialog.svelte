<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { Dialog } from 'bits-ui';
	import {
		X,
		UploadCloud,
		CheckCircle2,
		AlertTriangle,
		Package,
		ShieldCheck
	} from '@lucide/svelte';
	import { apiFetch } from '$lib/session.svelte.js';
	import Input from '$lib/components/primitives/forms/Input.svelte';
	import {
		planPackage,
		enqueuePackageInstall,
		enqueueRegistryInstall,
		planRegistryPackage,
		pollPackageJob,
		isPackageFile,
		installReportOf,
		readSignatureFile,
		PackageClientError,
		type FetchImpl,
		type PackagePlan,
		type PackageInstallReport,
		type ValidationDetail,
		type PackageOptions,
		type RegistrySource
	} from '$lib/packages/packagesClient.js';

	/**
	 * InstallPackageDialog — the Configure packages surface's install
	 * affordance. A Bits UI dialog with two sources: a package pick
	 * (.facet-pkg / .zip plus the publisher's optional .sig file), or a
	 * registry source (`{name, version}` — opens straight into the plan,
	 * the backend fetches the archive). Both land on the plan review
	 * (editable target names and ticked suggested roles, each change re-runs
	 * the plan), then the install job's outcome driven by the status poll:
	 * the counters report on success, the backend's refusal message and
	 * structured details on an expected failure. A wait-mode timeout closes
	 * the dialog while the job keeps running — the notification reports it.
	 */
	let {
		/** Two-way bindable open state. */
		open = $bindable(false),
		/** Registry install source — when set, the dialog skips the pick step
		 *  and plans the named release straight away. */
		source = null,
		/** Called after a package installs with the report — the package name
		 *  is `report.name`, so hosts can refresh their lists. */
		oninstalled,
		/** Injectable fetch — defaults to `apiFetch` (token refresh + 401 recovery). Stories stub it. */
		fetchImpl = apiFetch as unknown as FetchImpl
	}: {
		open?: boolean;
		source?: RegistrySource | null;
		oninstalled?: (report: PackageInstallReport) => void;
		fetchImpl?: FetchImpl;
	} = $props();

	type Phase =
		| { step: 'pick' }
		| { step: 'planning' }
		| { step: 'replanning' }
		| { step: 'review'; plan: PackagePlan }
		| { step: 'installing' }
		| { step: 'succeeded'; report: PackageInstallReport }
		| { step: 'failed'; message: string; details: ValidationDetail[] };

	let phase = $state<Phase>({ step: 'pick' });
	let file: File | null = $state(null);
	/** The publisher's detached signature file (upload mode, optional — the
	 *  registry mode needs none: the backend verifies the fetched archive). */
	let sigFile: File | null = $state(null);
	/** The current rename map and ticked roles — the review step's inputs. */
	let targets = $state<Record<string, string>>({});
	let tickedRoles = $state<string[]>([]);
	let errorMessage = $state<string | undefined>(undefined);
	let fileInput: HTMLInputElement | null = $state(null);
	let sigInput: HTMLInputElement | null = $state(null);

	const deadline = { pollMs: 500, timeoutMs: 120_000 };
	let replanTimer: ReturnType<typeof setTimeout> | null = null;

	function reset() {
		if (replanTimer) clearTimeout(replanTimer);
		replanTimer = null;
		phase = { step: 'pick' };
		file = null;
		sigFile = null;
		targets = {};
		tickedRoles = [];
		errorMessage = undefined;
		if (fileInput) fileInput.value = '';
		if (sigInput) sigInput.value = '';
	}

	function close() {
		open = false;
	}

	function handleOpenChange(v: boolean) {
		if (!v) {
			// Closed mid-run: keep the surface dismissible — the job keeps
			// running server-side and its notification reports the outcome.
			if (phase.step !== 'planning' && phase.step !== 'replanning') reset();
		}
		// Bits UI's internal close paths (the X / Escape / overlay click) go
		// through here, and in bits-ui 2.22 the write back into a `$bindable`
		// prop fires the host binding only when the prop value differs from
		// its last pushed value — without this explicit write the closed
		// state never reaches the host, and the host's next `open = true` is
		// a no-op (the dialog never remounts).
		open = v;
	}

	function handleFileChange(event: Event) {
		const input = event.target as HTMLInputElement;
		const picked = input.files?.[0] ?? null;
		errorMessage = undefined;
		if (!picked) {
			file = null;
			return;
		}
		// Client-side guard only — the backend sniffs the zip magic bytes.
		if (!isPackageFile(picked)) {
			file = null;
			errorMessage = m.packages_invalid();
			return;
		}
		file = picked;
	}

	function handleSigChange(event: Event) {
		const input = event.target as HTMLInputElement;
		sigFile = input.files?.[0] ?? null;
	}

	const pickable = $derived(file !== null && phase.step === 'pick');
	const busy = $derived(
		phase.step === 'planning' || phase.step === 'replanning' || phase.step === 'installing'
	);

	/** The signature the next upload carries — the .sig file's base64
	 *  content, or nothing when the pick stage has no file. */
	async function currentSignature(): Promise<string | undefined> {
		return sigFile ? await readSignatureFile(sigFile) : undefined;
	}

	/** The options the next plan/install call carries: filled renames and
	 *  the ticked roles, in the backend's grammar. */
	function currentOptions(): PackageOptions {
		const into: Record<string, string> = {};
		for (const [provided, target] of Object.entries(targets)) {
			const trimmed = target.trim();
			// A target equal to the provided name is the default — omit it so
			// the query stays minimal and the "(renamed)" hint stays honest.
			if (trimmed !== '' && trimmed !== provided) into[provided] = trimmed;
		}
		return { into, roles: [...tickedRoles] };
	}

	async function runPlan(): Promise<PackagePlan | null> {
		try {
			const plan = source
				? await planRegistryPackage(fetchImpl, source, currentOptions())
				: await planPackage(fetchImpl, file as File, currentOptions(), await currentSignature());
			errorMessage = undefined;
			return plan;
		} catch (e) {
			phase = {
				step: 'failed',
				message: e instanceof PackageClientError ? e.message : m.packages_check_failed(),
				details: []
			};
			return null;
		}
	}

	/** The registry mode's entry point: opened with a source, the dialog
	 *  plans the named release straight away — no pick step. The guard
	 *  keeps the effect from re-firing once the phase has moved on. */
	async function startRegistryPlan() {
		if (phase.step !== 'pick') return;
		phase = { step: 'planning' };
		const plan = await runPlan();
		if (!plan) return; // runPlan moved to the failed step
		targets = Object.fromEntries(plan.domains.map((d) => [d.provided, d.target]));
		tickedRoles = [];
		phase = { step: 'review', plan };
	}

	$effect(() => {
		if (open && source && phase.step === 'pick') {
			void startRegistryPlan();
		}
	});

	async function handlePick() {
		if (!file || phase.step !== 'pick') return;
		phase = { step: 'planning' };
		const plan = await runPlan();
		if (!plan) return; // runPlan moved to the failed step
		targets = Object.fromEntries(plan.domains.map((d) => [d.provided, d.target]));
		tickedRoles = [];
		phase = { step: 'review', plan };
	}

	/** Re-runs the plan when the review's inputs change (debounced). */
	function scheduleReplan() {
		if (phase.step !== 'review' && phase.step !== 'replanning') return;
		if (replanTimer) clearTimeout(replanTimer);
		phase = { step: 'replanning' };
		replanTimer = setTimeout(async () => {
			replanTimer = null;
			const plan = await runPlan();
			if (!plan) return; // runPlan moved to the failed step
			phase = { step: 'review', plan };
		}, 500);
	}

	function toggleRole(name: string) {
		if (tickedRoles.includes(name)) {
			tickedRoles = tickedRoles.filter((r) => r !== name);
		} else {
			tickedRoles = [...tickedRoles, name];
		}
		scheduleReplan();
	}

	async function handleInstall() {
		if (phase.step !== 'review') return;
		phase = { step: 'installing' };

		try {
			const enqueued = source
				? await enqueueRegistryInstall(fetchImpl, source, currentOptions())
				: await enqueuePackageInstall(
						fetchImpl,
						file as File,
						currentOptions(),
						await currentSignature()
					);
			const outcome = await pollPackageJob(fetchImpl, enqueued.jobId, deadline);

			if (outcome.mode === 'timeout') {
				// Same contract as the dialog's other async surfaces: the job
				// keeps running, the notification reports the outcome.
				phase = { step: 'installing' };
				close();
				return;
			}
			if (outcome.status.status === 'succeeded') {
				const report = installReportOf(outcome.status.result);
				if (report) {
					phase = { step: 'succeeded', report };
					oninstalled?.(report);
					return;
				}
				close();
				return;
			}

			phase = {
				step: 'failed',
				message: outcome.status.error ?? m.packages_check_failed(),
				details: outcome.status.details ?? []
			};
		} catch (e) {
			// The enqueue itself failed (network, gate) — back to the pick step
			// with the backend's message; the file stays chosen.
			phase = { step: 'pick' };
			errorMessage =
				e instanceof PackageClientError ? e.message : m.packages_request_failed({ status: 0 });
		}
	}
</script>

<Dialog.Root {open} onOpenChange={handleOpenChange}>
	<Dialog.Portal>
		<Dialog.Overlay class="dpkg-overlay" />
		<Dialog.Content class="dpkg-content">
			<Dialog.Title class="dpkg-title">{m.packages_dialog_title()}</Dialog.Title>
			<Dialog.Description class="dpkg-desc">
				{m.packages_dialog_desc()}
			</Dialog.Description>

			{#if phase.step === 'pick'}
				<div class="pick">
					<label class="dropzone">
						<input
							class="file-input"
							type="file"
							accept=".facet-pkg,.zip"
							onchange={handleFileChange}
							bind:this={fileInput}
						/>
						<UploadCloud size={20} strokeWidth={1.8} aria-hidden="true" />
						<span class="dropzone-text">
							{file ? file.name : m.packages_choose()}
						</span>
					</label>

					<label class="sig-row">
						<input
							class="sig-input"
							type="file"
							accept=".sig,.txt"
							onchange={handleSigChange}
							bind:this={sigInput}
						/>
						<ShieldCheck size={14} strokeWidth={1.8} aria-hidden="true" />
						<span class="sig-text">
							{sigFile ? sigFile.name : m.packages_sig_choose()}
						</span>
					</label>
					<p class="sig-hint">{m.packages_sig_hint()}</p>

					{#if errorMessage}
						<div class="err" role="alert">{errorMessage}</div>
					{/if}
				</div>

				<div class="actions">
					<button class="cancel-btn" type="button" onclick={close}>{m.common_cancel()}</button>
					<button class="primary-btn" type="button" disabled={!pickable} onclick={handlePick}>
						{m.packages_plan_button()}
					</button>
				</div>
			{:else if phase.step === 'planning' || phase.step === 'replanning'}
				<p class="phase-note" role="status">
					{phase.step === 'planning' ? m.packages_planning() : m.packages_rechecking()}
				</p>
			{:else if phase.step === 'review'}
				<div class="review">
					<div class="pkg-head">
						<Package size={18} strokeWidth={1.8} aria-hidden="true" />
						<div class="pkg-head-text">
							<p class="pkg-name">
								{m.packages_review_title({
									title: phase.plan.manifest.title || phase.plan.manifest.name,
									version: phase.plan.manifest.version
								})}
							</p>
							{#if phase.plan.manifest.publisher}
								<span class="pkg-publisher">
									{m.packages_publisher({ publisher: phase.plan.manifest.publisher })}
								</span>
							{/if}
						</div>
					</div>

					<div class="section">
						<p class="section-label">{m.packages_domains_label()}</p>
						{#each phase.plan.domains as domain (domain.provided)}
							<div class="domain-row">
								<span class="domain-provided">{domain.provided}</span>
								<span class="domain-arrow" aria-hidden="true">→</span>
								<div class="domain-target">
									<Input
										type="text"
										label={m.packages_target_label()}
										helper={m.packages_target_helper()}
										idScope={domain.provided}
										value={targets[domain.provided] ?? domain.target}
										oninput={(e) => {
											targets[domain.provided] = (e.currentTarget as HTMLInputElement).value;
											scheduleReplan();
										}}
									/>
								</div>
							</div>
						{/each}
						<p class="counts-line">
							{m.packages_doctypes_label()}: {phase.plan.doctypes.length}
							{#if phase.plan.doctypes.length > 0}
								<span class="counts-detail">{phase.plan.doctypes.join(', ')}</span>
							{/if}
						</p>
					</div>

					{#if phase.plan.role_templates.length > 0}
						<div class="section">
							<p class="section-label">
								{m.packages_templates_label()}: {phase.plan.role_templates.length}
							</p>
							<p class="counts-detail">{phase.plan.role_templates.join(', ')}</p>
						</div>
					{/if}

					{#if phase.plan.offered_roles.length > 0}
						<div class="section">
							<p class="section-label">{m.packages_roles_label()}</p>
							<p class="section-helper">{m.packages_roles_helper()}</p>
							{#each phase.plan.offered_roles as role (role)}
								<label class="role">
									<input
										type="checkbox"
										checked={tickedRoles.includes(role)}
										onchange={() => toggleRole(role)}
									/>
									<span class="role-label">{role}</span>
								</label>
							{/each}
						</div>
					{/if}

					{#if phase.plan.apps.length > 0 || phase.plan.seed_documents > 0}
						<div class="section">
							{#if phase.plan.apps.length > 0}
								<p class="counts-line">
									{m.packages_apps_label()}: {phase.plan.apps.length}
									<span class="counts-detail"
										>{phase.plan.apps.map((app) => app.slug).join(', ')}</span
									>
								</p>
							{/if}
							{#if phase.plan.seed_documents > 0}
								<p class="counts-line">
									{m.packages_seeds_label()}: {phase.plan.seed_documents}
								</p>
							{/if}
						</div>
					{/if}

					{#if errorMessage}
						<div class="err" role="alert">{errorMessage}</div>
					{/if}
				</div>

				<div class="actions">
					<button class="cancel-btn" type="button" onclick={reset}>{m.common_cancel()}</button>
					<button class="primary-btn" type="button" disabled={busy} onclick={handleInstall}>
						{m.packages_install_now()}
					</button>
				</div>
			{:else if phase.step === 'installing'}
				<p class="phase-note" role="status">{m.packages_installing()}</p>
			{:else if phase.step === 'succeeded'}
				<div class="report">
					<CheckCircle2 size={18} strokeWidth={1.8} aria-hidden="true" />
					<div class="report-text">
						<p class="report-domain">{phase.report.name} {phase.report.version}</p>
						<span class="report-line">
							{m.packages_report_line({
								domains: phase.report.domains.length,
								templates:
									phase.report.role_templates_created + phase.report.role_templates_updated,
								apps: phase.report.apps_created,
								seeds: phase.report.seed_documents_created
							})}
						</span>
					</div>
				</div>
				<div class="actions">
					<button class="cancel-btn" type="button" onclick={reset}
						>{m.packages_pick_another()}</button
					>
					<button class="primary-btn" type="button" onclick={close}>{m.common_done()}</button>
				</div>
			{:else if phase.step === 'failed'}
				<div class="failure" role="alert">
					<AlertTriangle size={18} strokeWidth={1.8} aria-hidden="true" />
					<div class="failure-text">
						<p class="failure-head">{m.packages_check_failed()}</p>
						<p class="failure-row">{phase.message}</p>
						{#if phase.details.length > 0}
							<ul class="failure-details">
								{#each phase.details as detail, index (index)}
									<li>{detail.field ? `${detail.field}: ` : ''}{detail.message}</li>
								{/each}
							</ul>
						{/if}
					</div>
				</div>
				<div class="actions">
					<button class="cancel-btn" type="button" onclick={reset}>
						{source ? m.packages_retry() : m.packages_pick_another()}
					</button>
				</div>
			{/if}

			<Dialog.Close class="close-btn" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.dpkg-overlay) {
		position: fixed;
		inset: 0;
		background: rgba(0, 0, 0, 0.45);
		z-index: 100;
	}

	:global(.dpkg-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(520px, 90vw);
		max-height: 85vh;
		overflow-y: auto;
		display: flex;
		flex-direction: column;
		gap: 14px;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		box-shadow: 0 12px 40px rgba(0, 0, 0, 0.25);
		z-index: 101;
		padding: 24px;
	}

	:global(.dpkg-title) {
		font-family: var(--font-display);
		font-size: 16px;
		font-weight: 600;
		margin: 0;
	}

	:global(.dpkg-desc) {
		font-size: 13px;
		color: var(--text-3);
		margin: 0;
		line-height: 1.45;
	}

	.pick {
		display: flex;
		flex-direction: column;
		gap: 10px;
	}

	.dropzone {
		display: flex;
		align-items: center;
		gap: 10px;
		border: 1px dashed var(--border-strong);
		border-radius: var(--r);
		padding: 14px;
		cursor: pointer;
		color: var(--text-2);
	}

	.dropzone:hover {
		background: var(--surface-2);
	}

	.dropzone:focus-within {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	.file-input {
		font-size: 12px;
		color: var(--text-2);
	}

	.file-input:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	.dropzone-text {
		font-size: 13px;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.sig-row {
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 6px 10px;
		border: 1px dashed var(--border-2);
		border-radius: var(--radius-2);
		color: var(--text-2);
		cursor: pointer;
	}

	.sig-row:hover {
		color: var(--text-1);
	}

	.sig-row:focus-within {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	.sig-input {
		font-size: 12px;
		color: var(--text-2);
	}

	.sig-text {
		font-size: 12px;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.sig-hint {
		font-size: 11px;
		color: var(--text-3);
	}

	.review {
		display: flex;
		flex-direction: column;
		gap: 14px;
	}

	.pkg-head {
		display: flex;
		align-items: center;
		gap: 10px;
		color: var(--text-2);
	}

	.pkg-head-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
	}

	.pkg-name {
		margin: 0;
		font-weight: 600;
		font-size: 14px;
		color: var(--text);
	}

	.pkg-publisher {
		font-size: 12px;
		color: var(--text-3);
	}

	.section {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.section-label {
		margin: 0;
		font-size: 12px;
		font-weight: 600;
		color: var(--text-2);
	}

	.section-helper {
		margin: 0;
		font-size: 12px;
		color: var(--text-3);
	}

	.domain-row {
		display: flex;
		align-items: center;
		gap: 10px;
	}

	.domain-provided {
		font-family: var(--font-mono);
		font-size: 13px;
		color: var(--text);
		min-width: 80px;
	}

	.domain-arrow {
		color: var(--text-3);
	}

	.domain-target {
		flex: 1;
		min-width: 0;
	}

	.counts-line {
		margin: 0;
		font-size: 12.5px;
		color: var(--text-2);
	}

	.counts-detail {
		color: var(--text-3);
		font-family: var(--font-mono);
		font-size: 11.5px;
		overflow-wrap: anywhere;
	}

	.role {
		display: flex;
		align-items: center;
		gap: 8px;
		cursor: pointer;
		font-size: 13px;
		color: var(--text);
	}

	.role input {
		accent-color: var(--accent);
	}

	.role input:focus-visible {
		outline: 2px solid var(--accent-ink);
		outline-offset: 2px;
	}

	.role-label {
		font-family: var(--font-mono);
		font-size: 12.5px;
	}

	.phase-note {
		font-size: 13px;
		color: var(--text-2);
		margin: 8px 0;
	}

	.report {
		display: flex;
		align-items: center;
		gap: 8px;
		color: var(--ok);
		font-size: 13px;
	}

	.report-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
	}

	.report-domain {
		margin: 0;
		font-weight: 600;
		color: var(--text);
	}

	.report-line {
		font-family: var(--font-mono);
		color: var(--text);
	}

	.failure {
		display: flex;
		gap: 10px;
		padding: 12px;
		background: var(--danger-weak);
		border-radius: var(--r);
		color: var(--danger);
	}

	.failure-text {
		display: flex;
		flex-direction: column;
		gap: 4px;
		font-size: 13px;
	}

	.failure-head {
		margin: 0;
		font-weight: 600;
	}

	.failure-row {
		margin: 0;
		font-family: var(--font-mono);
		font-size: 12px;
		overflow-wrap: anywhere;
	}

	.failure-details {
		margin: 0;
		padding-left: 16px;
		font-size: 12px;
		overflow-wrap: anywhere;
	}

	.err {
		font-size: 12.5px;
		color: var(--danger);
		padding: 8px 10px;
		background: var(--danger-weak);
		border-radius: var(--r);
	}

	.actions {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
		margin-top: 2px;
	}

	.cancel-btn,
	.primary-btn {
		padding: 6px 14px;
		border-radius: var(--r);
		font-size: 12.5px;
		font-weight: 600;
		cursor: pointer;
	}

	.cancel-btn {
		border: 1px solid var(--border-strong);
		background: var(--surface);
		color: var(--text);
	}

	.cancel-btn:hover {
		background: var(--sunken);
	}

	.primary-btn {
		border: 1px solid var(--accent);
		background: var(--accent);
		/* Gold fill carries dark text — see tokens: "Gold fill ≠ gold text". */
		color: var(--on-accent);
	}

	.primary-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}

	:global(.dpkg-content .close-btn) {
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

	:global(.dpkg-content .close-btn:hover) {
		background: var(--sunken);
		color: var(--text);
	}
</style>
