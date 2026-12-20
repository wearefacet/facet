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
		ArrowRight,
		ShieldCheck
	} from '@lucide/svelte';
	import { apiFetch } from '$lib/session.svelte.js';
	import {
		planPackageUpgrade,
		enqueuePackageUpgrade,
		planRegistryUpgrade,
		enqueueRegistryUpgrade,
		pollPackageJob,
		isPackageFile,
		readSignatureFile,
		upgradeReportOf,
		PackageClientError,
		type FetchImpl,
		type UpgradePlan,
		type UpgradeReport,
		type ValidationDetail,
		type RegistrySource
	} from '$lib/packages/packagesClient.js';

	/**
	 * UpgradePackageDialog — the Configure packages surface's upgrade
	 * affordance for one installed package. Uploads the new release's
	 * `.facet-pkg` (plus the publisher's optional `.sig`), shows the dry-run
	 * plan — the version move, the drift list (customized surfaces), the
	 * role-template impact preview, and the doctypes the release drops —
	 * then enqueues the upgrade job and follows it through the status poll.
	 * A drift list demands the explicit partial-upgrade confirmation
	 * (`allow_partial=true`): the customized surfaces keep their content
	 * and the record lands `partially_upgraded`.
	 *
	 * With a registry `source` the dialog skips the pick step and plans the
	 * named release straight away — the backend fetches the archive from
	 * the registry (sha256 + signature verified), so there is no upload and
	 * no signature. A plan failure lands on the failed step, never back on
	 * the pick step: the entry effect would re-plan in a loop.
	 */
	let {
		/** Two-way bindable open state. */
		open = $bindable(false),
		/** The installed package's name — the upgrade route's target. */
		packageName,
		/** Registry upgrade source — when set, the dialog plans the named
		 *  release straight away (no upload step). */
		source = null as RegistrySource | null,
		/** Called after an upgrade job lands (success or skip-partial) — hosts refresh their lists. */
		onchanged,
		/** Injectable fetch — defaults to `apiFetch` (token refresh + 401 recovery). Stories stub it. */
		fetchImpl = apiFetch as unknown as FetchImpl
	}: {
		open?: boolean;
		packageName: string;
		source?: RegistrySource | null;
		onchanged?: () => void;
		fetchImpl?: FetchImpl;
	} = $props();

	type Phase =
		| { step: 'pick' }
		| { step: 'planning' }
		| { step: 'review'; plan: UpgradePlan }
		| { step: 'installing' }
		| { step: 'succeeded'; report: UpgradeReport }
		| { step: 'failed'; message: string; details: ValidationDetail[] };

	let phase = $state<Phase>({ step: 'pick' });
	let file: File | null = $state(null);
	let sigFile: File | null = $state(null);
	/** The partial-upgrade confirmation — required when the plan lists drift. */
	let allowPartial = $state(false);
	let errorMessage = $state<string | undefined>(undefined);
	let fileInput: HTMLInputElement | null = $state(null);
	let sigInput: HTMLInputElement | null = $state(null);

	const deadline = { pollMs: 500, timeoutMs: 120_000 };

	function reset() {
		phase = { step: 'pick' };
		file = null;
		sigFile = null;
		allowPartial = false;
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
			if (phase.step !== 'planning') reset();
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
	const busy = $derived(phase.step === 'planning' || phase.step === 'installing');

	/** The review's execute gate: a drifted surface demands the explicit
	 *  partial-upgrade confirmation before the job may enqueue. */
	const partialConfirmed = $derived(
		phase.step !== 'review' || phase.plan.drift.length === 0 || allowPartial
	);

	async function handlePlan() {
		if (!file || phase.step !== 'pick') return;
		phase = { step: 'planning' };
		try {
			const signature = sigFile ? await readSignatureFile(sigFile) : undefined;
			const plan = await planPackageUpgrade(fetchImpl, packageName, file, signature);
			allowPartial = false;
			phase = { step: 'review', plan };
		} catch (e) {
			phase = { step: 'pick' };
			errorMessage =
				e instanceof PackageClientError ? e.message : m.packages_request_failed({ status: 0 });
		}
	}

	/** The registry mode's entry point: opened with a source, the dialog
	 *  plans the named release straight away — no pick step. The guard
	 *  keeps the effect from re-firing once the phase has moved on, and a
	 *  plan failure lands on the failed step (back to pick would re-plan in
	 *  a loop); the failed step's reset re-enters through the effect. */
	async function startRegistryPlan() {
		if (phase.step !== 'pick' || !source) return;
		phase = { step: 'planning' };
		try {
			const plan = await planRegistryUpgrade(fetchImpl, packageName, source);
			allowPartial = false;
			errorMessage = undefined;
			phase = { step: 'review', plan };
		} catch (e) {
			phase = {
				step: 'failed',
				message: e instanceof PackageClientError ? e.message : m.packages_check_failed(),
				details: []
			};
		}
	}

	$effect(() => {
		if (open && source && phase.step === 'pick') {
			void startRegistryPlan();
		}
	});

	async function handleUpgrade() {
		if (phase.step !== 'review' || !partialConfirmed) return;
		if (!source && !file) return;
		const plan = phase.step === 'review' ? phase.plan : null;
		if (!plan) return;
		phase = { step: 'installing' };

		try {
			const signature = sigFile ? await readSignatureFile(sigFile) : undefined;
			const allowPartialNow = plan.drift.length > 0 ? allowPartial : false;
			const enqueued = source
				? await enqueueRegistryUpgrade(fetchImpl, packageName, source, {
						allowPartial: allowPartialNow
					})
				: await enqueuePackageUpgrade(fetchImpl, packageName, file as File, {
						signature,
						allowPartial: allowPartialNow
					});
			const outcome = await pollPackageJob(fetchImpl, enqueued.jobId, deadline);

			if (outcome.mode === 'timeout') {
				// Same contract as the install dialog: the job keeps running,
				// the notification reports the outcome.
				phase = { step: 'installing' };
				close();
				return;
			}
			if (outcome.status.status === 'succeeded') {
				const report = upgradeReportOf(outcome.status.result);
				if (report) {
					phase = { step: 'succeeded', report };
					onchanged?.();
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
			// The enqueue itself failed — including the `409` when drift
			// appeared between the plan and the execute: back to the pick
			// state with the backend's message. In registry mode the entry
			// effect re-plans straight away; in upload mode the admin picks
			// the archive again.
			phase = { step: 'pick' };
			errorMessage =
				e instanceof PackageClientError ? e.message : m.packages_request_failed({ status: 0 });
		}
	}

	/** A surface kind the dialog renders with a plain label; the ids stay
	 *  qualified (`crm.Deal.pipeline`, `iam.RoleTemplate.crm_sales`). */
	function driftState(state: string): string {
		return state === 'deleted'
			? m.packages_upgrade_drift_deleted()
			: m.packages_upgrade_drift_modified();
	}

	function roleName(roleId: string): string {
		return roleId.startsWith('iam.Roles.') ? roleId.slice('iam.Roles.'.length) : roleId;
	}
</script>

<Dialog.Root {open} onOpenChange={handleOpenChange}>
	<Dialog.Portal>
		<Dialog.Overlay class="upkg-overlay" />
		<Dialog.Content class="upkg-content">
			<Dialog.Title class="upkg-title"
				>{m.packages_upgrade_title({ name: packageName })}</Dialog.Title
			>
			<Dialog.Description class="upkg-desc">
				{source ? m.packages_upgrade_desc_registry() : m.packages_upgrade_desc()}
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
							{file ? file.name : m.packages_upgrade_choose()}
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
					<button class="primary-btn" type="button" disabled={!pickable} onclick={handlePlan}>
						{m.packages_plan_button()}
					</button>
				</div>
			{:else if phase.step === 'planning'}
				<p class="phase-note" role="status">{m.packages_upgrade_planning()}</p>
			{:else if phase.step === 'review'}
				{@const plan = phase.plan}
				<div class="review">
					<div class="pkg-head">
						<ArrowRight size={18} strokeWidth={1.8} aria-hidden="true" />
						<div class="pkg-head-text">
							<p class="pkg-name">
								{m.packages_upgrade_from_to({
									installed: plan.installed_version,
									target: plan.target_version
								})}
							</p>
							<span class="pkg-sub">
								{m.packages_upgrade_domains_line({ count: plan.domains.length })}
								{m.packages_upgrade_doctypes_line({ count: plan.doctypes.length })}
							</span>
						</div>
					</div>

					{#if plan.drift.length > 0}
						<div class="section drift">
							<p class="section-label">{m.packages_upgrade_drift_label()}</p>
							<p class="drift-warning">
								{m.packages_upgrade_drift_warning({ count: plan.drift.length })}
							</p>
							<ul class="drift-list">
								{#each plan.drift as entry, index (index)}
									<li>
										<span class="drift-kind">{entry.kind}</span>
										<span class="drift-id">{entry.id}</span>
										<span class="drift-state">{driftState(entry.state)}</span>
									</li>
								{/each}
							</ul>
							{#if (plan.seed_conflicts?.length ?? 0) > 0}
								<p class="seed-conflicts-label">{m.packages_upgrade_seed_conflicts()}</p>
								<ul class="seed-conflicts">
									{#each plan.seed_conflicts as conflict, index (index)}
										<li>{conflict}</li>
									{/each}
								</ul>
							{/if}
							<label class="partial">
								<input type="checkbox" bind:checked={allowPartial} />
								<span>{m.packages_upgrade_partial_label()}</span>
							</label>
						</div>
					{/if}

					{#if plan.template_impact.length > 0}
						<div class="section">
							<p class="section-label">{m.packages_upgrade_impact_label()}</p>
							{#each plan.template_impact as impact, index (index)}
								<div class="impact">
									<p class="impact-template">{impact.template}</p>
									{#each impact.roles as role, roleIndex (roleIndex)}
										<p class="impact-role">
											<span class="impact-role-name">{roleName(role.role)}</span>
											<span class="impact-role-meta">
												{m.packages_impact_members({ count: role.members })}
												· +{role.lines_added.length} / −{role.lines_removed.length}
												{#if role.widens}
													<span class="widens">{m.packages_impact_widens()}</span>
												{/if}
											</span>
										</p>
									{/each}
								</div>
							{/each}
						</div>
					{/if}

					{#if plan.removed_doctypes.length > 0}
						<div class="section">
							<p class="section-label">{m.packages_upgrade_removed_label()}</p>
							<p class="counts-detail">{plan.removed_doctypes.join(', ')}</p>
						</div>
					{/if}

					{#if plan.apps.length > 0 || plan.seed_documents > 0}
						<div class="section">
							{#if plan.apps.length > 0}
								<p class="counts-line">
									{m.packages_apps_label()}: {plan.apps.length}
									<span class="counts-detail">{plan.apps.map((app) => app.slug).join(', ')}</span>
								</p>
							{/if}
							{#if plan.seed_documents > 0}
								<p class="counts-line">
									{m.packages_seeds_label()}: {plan.seed_documents}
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
					<button
						class="primary-btn"
						type="button"
						disabled={busy || !partialConfirmed}
						onclick={handleUpgrade}
					>
						{m.packages_upgrade_execute()}
					</button>
				</div>
			{:else if phase.step === 'installing'}
				<p class="phase-note" role="status">{m.packages_upgrade_executing()}</p>
			{:else if phase.step === 'succeeded'}
				<div class="report">
					<CheckCircle2 size={18} strokeWidth={1.8} aria-hidden="true" />
					<div class="report-text">
						<p class="report-domain">
							{phase.report.name}
							{phase.report.version}
						</p>
						{#if phase.report.status === 'partially_upgraded'}
							<span class="report-partial">{m.packages_upgrade_status_partial()}</span>
						{/if}
						<span class="report-line">
							{m.packages_upgrade_report_line({
								doctypes: phase.report.doctypes_updated + phase.report.doctypes_created,
								templates:
									phase.report.role_templates_updated + phase.report.role_templates_created,
								apps: phase.report.apps_updated,
								seeds: phase.report.seed_documents_created
							})}
						</span>
						{#if phase.report.skipped_surfaces.length > 0}
							<span class="report-skip">
								{m.packages_upgrade_skipped({ surfaces: phase.report.skipped_surfaces.join(', ') })}
							</span>
						{/if}
						{#if phase.report.warnings.length > 0}
							<ul class="report-warnings">
								{#each phase.report.warnings as warning, index (index)}
									<li>{warning}</li>
								{/each}
							</ul>
						{/if}
					</div>
				</div>
				<div class="actions">
					<button class="cancel-btn" type="button" onclick={reset}
						>{m.packages_upgrade_pick_another()}</button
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
					<button class="cancel-btn" type="button" onclick={reset}
						>{m.packages_upgrade_pick_another()}</button
					>
				</div>
			{/if}

			<Dialog.Close class="close-btn" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.upkg-overlay) {
		position: fixed;
		inset: 0;
		background: rgb(0 0 0 / 0.45);
		z-index: 90;
	}

	:global(.upkg-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(560px, calc(100vw - 32px));
		max-height: calc(100vh - 64px);
		overflow-y: auto;
		background: var(--surface);
		border: 1px solid var(--border);
		border-radius: var(--r-lg);
		box-shadow: 0 24px 64px rgb(0 0 0 / 0.28);
		padding: 22px;
		display: flex;
		flex-direction: column;
		gap: 14px;
		z-index: 91;
	}

	:global(.upkg-title) {
		font: var(--font-display);
		font-size: 16px;
		color: var(--text-1);
	}

	:global(.upkg-desc) {
		font-size: 13px;
		color: var(--text-3);
	}

	.pick {
		display: flex;
		flex-direction: column;
		gap: 10px;
	}

	.dropzone {
		display: flex;
		align-items: center;
		gap: 12px;
		padding: 18px 14px;
		border: 1px dashed var(--border-strong);
		border-radius: var(--radius-2);
		cursor: pointer;
		color: var(--text-2);
	}

	.dropzone:hover {
		color: var(--text-1);
		border-color: var(--accent);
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
		color: var(--text-1);
	}

	.pkg-head-text {
		display: flex;
		flex-direction: column;
		gap: 2px;
	}

	.pkg-name {
		font-size: 14px;
		font-weight: 600;
	}

	.pkg-sub {
		font-size: 12px;
		color: var(--text-3);
	}

	.section {
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	.section-label {
		font-size: 11px;
		font-weight: 600;
		letter-spacing: 0.04em;
		text-transform: uppercase;
		color: var(--text-3);
	}

	.drift {
		padding: 10px 12px;
		border: 1px solid var(--border-2);
		border-radius: var(--radius-2);
	}

	.drift-warning {
		font-size: 12px;
		color: var(--text-2);
	}

	.drift-list {
		display: flex;
		flex-direction: column;
		gap: 4px;
		font-size: 12px;
		color: var(--text-1);
	}

	.drift-kind {
		display: inline-block;
		min-width: 104px;
		font-family: var(--font-mono);
		font-size: 11px;
		color: var(--text-3);
	}

	.drift-id {
		font-family: var(--font-mono);
		font-size: 11px;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.drift-state {
		color: var(--text-3);
	}

	.seed-conflicts-label {
		font-size: 12px;
		color: var(--text-2);
	}

	.seed-conflicts {
		display: flex;
		flex-direction: column;
		gap: 2px;
		font-size: 11px;
		color: var(--text-3);
	}

	.partial {
		display: flex;
		align-items: center;
		gap: 8px;
		font-size: 12px;
		color: var(--text-1);
		margin-top: 4px;
	}

	.impact {
		display: flex;
		flex-direction: column;
		gap: 4px;
		padding: 8px 10px;
		border: 1px solid var(--border-2);
		border-radius: var(--radius-2);
	}

	.impact-template {
		font-size: 12px;
		font-weight: 600;
		color: var(--text-1);
	}

	.impact-role {
		display: flex;
		align-items: baseline;
		gap: 8px;
		font-size: 12px;
	}

	.impact-role-name {
		color: var(--text-1);
	}

	.impact-role-meta {
		color: var(--text-3);
	}

	.widens {
		display: inline-block;
		margin-left: 6px;
		padding: 0 6px;
		border-radius: var(--radius-2);
		background: var(--surface-2);
		font-size: 10px;
		color: var(--text-2);
	}

	.counts-line {
		font-size: 12px;
		color: var(--text-2);
	}

	.counts-detail {
		font-size: 12px;
		color: var(--text-3);
	}

	.phase-note {
		font-size: 13px;
		color: var(--text-2);
	}

	.report {
		display: flex;
		gap: 10px;
		color: var(--ok);
	}

	.report-text {
		display: flex;
		flex-direction: column;
		gap: 4px;
	}

	.report-domain {
		font-size: 14px;
		font-weight: 600;
		color: var(--text-1);
	}

	.report-partial {
		font-size: 12px;
		color: var(--text-2);
	}

	.report-line {
		font-size: 12px;
		color: var(--text-2);
	}

	.report-skip {
		font-size: 11px;
		color: var(--text-3);
		font-family: var(--font-mono);
	}

	.report-warnings {
		display: flex;
		flex-direction: column;
		gap: 2px;
		font-size: 11px;
		color: var(--text-3);
	}

	.failure {
		display: flex;
		gap: 10px;
		color: var(--danger);
	}

	.failure-text {
		display: flex;
		flex-direction: column;
		gap: 4px;
	}

	.failure-head {
		font-size: 13px;
		font-weight: 600;
	}

	.failure-row {
		font-size: 12px;
		color: var(--text-2);
	}

	.failure-details {
		display: flex;
		flex-direction: column;
		gap: 2px;
		font-size: 11px;
		color: var(--text-3);
	}

	.err {
		font-size: 12px;
		color: var(--danger);
		padding: 8px 10px;
		border: 1px solid var(--danger-weak);
		border-radius: var(--radius-2);
		background: var(--danger-weak);
	}

	.actions {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
	}

	.cancel-btn,
	.primary-btn {
		padding: 7px 14px;
		font-size: 13px;
		border-radius: var(--r);
		cursor: pointer;
	}

	.cancel-btn {
		border: 1px solid var(--border-2);
		background: transparent;
		color: var(--text-2);
	}

	.cancel-btn:hover {
		color: var(--text-1);
	}

	.primary-btn {
		border: none;
		background: var(--accent);
		color: var(--on-accent);
	}

	.primary-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}

	:global(.upkg-content .close-btn) {
		position: absolute;
		top: 14px;
		right: 14px;
		display: flex;
		align-items: center;
		justify-content: center;
		width: 26px;
		height: 26px;
		border: none;
		border-radius: var(--r);
		background: transparent;
		color: var(--text-3);
		cursor: pointer;
	}

	:global(.upkg-content .close-btn:hover) {
		color: var(--text-1);
		background: var(--surface-2);
	}
</style>
