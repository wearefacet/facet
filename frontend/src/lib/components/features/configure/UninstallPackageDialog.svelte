<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import { Dialog } from 'bits-ui';
	import { X, CheckCircle2, AlertTriangle, Trash2 } from '@lucide/svelte';
	import { apiFetch } from '$lib/session.svelte.js';
	import {
		enqueuePackageUninstall,
		pollPackageJob,
		uninstallReportOf,
		PackageClientError,
		type FetchImpl,
		type UninstallReport,
		type ValidationDetail
	} from '$lib/packages/packagesClient.js';

	/**
	 * UninstallPackageDialog — the Configure packages surface's uninstall
	 * affordance for one installed package. Renders what the teardown
	 * drops from the record's own content (the domain map, the app and
	 * template surfaces), points at the domain export for the data the
	 * uninstall removes, and demands an explicit export confirmation before
	 * the job enqueues. The outcome follows the status poll: the teardown
	 * counters on success, the backend's refusal message on a denied gate.
	 */
	let {
		/** Two-way bindable open state. */
		open = $bindable(false),
		/** The installed package's name — the uninstall route's target. */
		packageName,
		/** The page's mapped `InstalledRow` (camelCase keys) — not the raw
		 *  `core.InstalledPackage` document. Renders the domain map and the
		 *  surface counts. */
		record = null,
		/** Called after the uninstall job lands — hosts refresh their lists. */
		onchanged,
		/** Injectable fetch — defaults to `apiFetch` (token refresh + 401 recovery). Stories stub it. */
		fetchImpl = apiFetch as unknown as FetchImpl
	}: {
		open?: boolean;
		packageName: string;
		record?: Record<string, unknown> | null;
		onchanged?: () => void;
		fetchImpl?: FetchImpl;
	} = $props();

	type Phase =
		| { step: 'confirm' }
		| { step: 'installing' }
		| { step: 'succeeded'; report: UninstallReport }
		| { step: 'failed'; message: string; details: ValidationDetail[] };

	let phase = $state<Phase>({ step: 'confirm' });
	let exported = $state(false);
	let errorMessage = $state<string | undefined>(undefined);

	const deadline = { pollMs: 500, timeoutMs: 120_000 };

	function reset() {
		phase = { step: 'confirm' };
		exported = false;
		errorMessage = undefined;
	}

	function close() {
		open = false;
	}

	function handleOpenChange(v: boolean) {
		if (!v) {
			// Closed mid-run: keep the surface dismissible — the job keeps
			// running server-side and its notification reports the outcome.
			if (phase.step !== 'installing') reset();
		}
		// Same bits-ui 2.22 write-back as the install dialog: without it the
		// X / Escape close never reaches the host binding and the next open
		// is a no-op.
		open = v;
	}

	/** The live domain names the uninstall drops — the record's domain map
	 *  targets (the provided names are the package's, the targets are what
	 *  actually landed). */
	const targetDomains = $derived.by(() => {
		const map = record?.domainMap;
		if (!map || typeof map !== 'object') return [] as string[];
		return Object.values(map as Record<string, unknown>).filter(
			(v): v is string => typeof v === 'string'
		);
	});

	/** The record's surface kinds: app slugs and role-template names. */
	const appSurfaces = $derived(surfaceIds('app'));
	const templateSurfaces = $derived(surfaceIds('role_template'));

	function surfaceIds(kind: string): string[] {
		const surfaces = record?.['surfaces'];
		if (!Array.isArray(surfaces)) return [];
		return surfaces
			.filter(
				(s): s is { kind: string; id: string } =>
					!!s && typeof s === 'object' && (s as { kind?: unknown }).kind === kind
			)
			.map((s) => s.id);
	}

	const confirmed = $derived(phase.step === 'confirm' && exported);

	async function handleUninstall() {
		if (phase.step !== 'confirm' || !exported) return;
		phase = { step: 'installing' };

		try {
			const enqueued = await enqueuePackageUninstall(fetchImpl, packageName);
			const outcome = await pollPackageJob(fetchImpl, enqueued.jobId, deadline);

			if (outcome.mode === 'timeout') {
				// Same contract as the install dialog: the job keeps running,
				// the notification reports the outcome.
				phase = { step: 'installing' };
				close();
				return;
			}
			if (outcome.status.status === 'succeeded') {
				const report = uninstallReportOf(outcome.status.result);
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
			// The enqueue itself failed (a denied gate, the 404 of an already
			// uninstalled package) — back to the confirm step.
			phase = { step: 'confirm' };
			errorMessage =
				e instanceof PackageClientError ? e.message : m.packages_request_failed({ status: 0 });
		}
	}

	function bareSurfaceId(id: string): string {
		const dot = id.lastIndexOf('.');
		return dot >= 0 ? id.slice(dot + 1) : id;
	}
</script>

<Dialog.Root {open} onOpenChange={handleOpenChange}>
	<Dialog.Portal>
		<Dialog.Overlay class="unpkg-overlay" />
		<Dialog.Content class="unpkg-content">
			<Dialog.Title class="unpkg-title">
				{m.packages_uninstall_title({ name: packageName })}
			</Dialog.Title>
			<Dialog.Description class="unpkg-desc">
				{m.packages_uninstall_desc()}
			</Dialog.Description>

			{#if phase.step === 'confirm'}
				<div class="confirm">
					<div class="section">
						<p class="section-label">{m.packages_uninstall_domains_label()}</p>
						{#if targetDomains.length > 0}
							<p class="counts-detail">{targetDomains.join(', ')}</p>
						{:else}
							<p class="counts-detail">{m.packages_uninstall_no_domains()}</p>
						{/if}
					</div>

					{#if templateSurfaces.length > 0 || appSurfaces.length > 0}
						<div class="section">
							{#if templateSurfaces.length > 0}
								<p class="counts-line">
									{m.packages_templates_label()}: {templateSurfaces.length}
									<span class="counts-detail">{templateSurfaces.map(bareSurfaceId).join(', ')}</span
									>
								</p>
							{/if}
							{#if appSurfaces.length > 0}
								<p class="counts-line">
									{m.packages_apps_label()}: {appSurfaces.length}
									<span class="counts-detail">{appSurfaces.map(bareSurfaceId).join(', ')}</span>
								</p>
							{/if}
						</div>
					{/if}

					<p class="export-note">{m.packages_uninstall_export_note()}</p>

					<label class="confirm-check">
						<input type="checkbox" bind:checked={exported} />
						<span>{m.packages_uninstall_confirm()}</span>
					</label>

					{#if errorMessage}
						<div class="err" role="alert">{errorMessage}</div>
					{/if}
				</div>

				<div class="actions">
					<button class="cancel-btn" type="button" onclick={close}>{m.common_cancel()}</button>
					<button class="danger-btn" type="button" disabled={!confirmed} onclick={handleUninstall}>
						<Trash2 size={14} strokeWidth={1.8} aria-hidden="true" />
						{m.packages_uninstall_execute()}
					</button>
				</div>
			{:else if phase.step === 'installing'}
				<p class="phase-note" role="status">{m.packages_uninstall_executing()}</p>
			{:else if phase.step === 'succeeded'}
				<div class="report">
					<CheckCircle2 size={18} strokeWidth={1.8} aria-hidden="true" />
					<div class="report-text">
						<p class="report-domain">{phase.report.name}</p>
						<span class="report-line">
							{m.packages_uninstall_report_line({
								domains: phase.report.domains_dropped,
								templates: phase.report.role_templates_deleted,
								apps: phase.report.apps_disabled
							})}
						</span>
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
					<button class="cancel-btn" type="button" onclick={reset}>{m.common_cancel()}</button>
				</div>
			{/if}

			<Dialog.Close class="close-btn" title={m.common_close()}>
				<X size={16} stroke-width={1.8} />
			</Dialog.Close>
		</Dialog.Content>
	</Dialog.Portal>
</Dialog.Root>

<style>
	:global(.unpkg-overlay) {
		position: fixed;
		inset: 0;
		background: rgb(0 0 0 / 0.45);
		z-index: 90;
	}

	:global(.unpkg-content) {
		position: fixed;
		top: 50%;
		left: 50%;
		transform: translate(-50%, -50%);
		width: min(480px, calc(100vw - 32px));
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

	:global(.unpkg-title) {
		font: var(--font-display);
		font-size: 16px;
		color: var(--text-1);
	}

	:global(.unpkg-desc) {
		font-size: 13px;
		color: var(--text-3);
	}

	.confirm {
		display: flex;
		flex-direction: column;
		gap: 12px;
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

	.counts-line {
		font-size: 12px;
		color: var(--text-2);
	}

	.counts-detail {
		font-size: 12px;
		color: var(--text-3);
	}

	.export-note {
		font-size: 12px;
		color: var(--text-2);
		padding: 8px 10px;
		border: 1px solid var(--border-2);
		border-radius: var(--radius-2);
		background: var(--surface-2);
	}

	.confirm-check {
		display: flex;
		align-items: center;
		gap: 8px;
		font-size: 12px;
		color: var(--text-1);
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

	.report-line {
		font-size: 12px;
		color: var(--text-2);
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
	.primary-btn,
	.danger-btn {
		display: inline-flex;
		align-items: center;
		gap: 6px;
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

	.danger-btn {
		border: none;
		background: var(--danger);
		color: var(--on-accent);
	}

	.primary-btn:disabled,
	.danger-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}

	:global(.unpkg-content .close-btn) {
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

	:global(.unpkg-content .close-btn:hover) {
		color: var(--text-1);
		background: var(--surface-2);
	}
</style>
