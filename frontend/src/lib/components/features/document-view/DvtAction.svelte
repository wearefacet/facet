<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import Button from '$lib/components/primitives/actions/Button.svelte';
	import AlertBanner from '$lib/components/primitives/content/AlertBanner.svelte';
	import ActionArgsDialog, { argControl } from './ActionArgsDialog.svelte';
	import { confirm } from '$lib/confirm.svelte';
	import { toast } from '$lib/toast.svelte.js';
	import { can } from '$lib/permissions.svelte';
	import { toBannerError } from '$lib/datasource/bannerError.js';
	import { actionStateAllowed } from '$lib/doctype/types.js';
	import type { ActionNode, ReferenceClickHandler } from '$lib/template-types';
	import type { DocumentResponse } from '$lib/datasource/types';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import type { DoctypeDef } from '$lib/doctype/types.js';
	import type { FieldErrorMap } from '$lib/doctype/fieldErrors.js';
	import type { FieldStageRegistrar } from './fieldStage.js';

	/**
	 * Action button node — runs one named doctype action on the current
	 * document. Mirrors the show page's action menu: the entry hides when the
	 * role lacks the grant, the doctype does not declare the action, or the
	 * action's state gate excludes the current content. An action with
	 * required arguments opens `ActionArgsDialog`; the backend re-checks every
	 * call, so a stale grant surfaces as a banner, never a silent success.
	 */
	let {
		template,
		document,
		driver,
		def,
		onactiondone,
		...rest
	}: {
		template: ActionNode;
		document: DocumentResponse;
		driver?: DataDriver;
		def?: DoctypeDef;
		/** Called after a successful action so the host can refresh. */
		onactiondone?: () => void | Promise<void>;
		// Accepted so the shared renderer can pass one prop bag to every node;
		// unused here.
		values?: Record<string, unknown>;
		fieldErrors?: FieldErrorMap;
		registerFieldStage?: FieldStageRegistrar;
		onreferenceclick?: ReferenceClickHandler;
	} = $props();

	const action = $derived(def?.actions.find((a) => a.key === template.action) ?? null);

	const visible = $derived(
		def !== undefined &&
			action !== null &&
			can(`${def.domain}.${def.doctype}`, template.action) &&
			actionStateAllowed(action, document.data)
	);

	let busy = $state(false);
	let error = $state<string | null>(null);
	let argsOpen = $state(false);

	/** A required arg with no input renderer cannot be collected — hide. */
	const unrenderable = $derived(
		action !== null && action.args.some((a) => a.required && argControl(a) === null)
	);

	async function runAction(args: Record<string, unknown>): Promise<boolean> {
		if (!driver || !def) return false;
		error = null;
		busy = true;
		try {
			await driver
				.domain(def.domain)
				.doctype(def.doctype)
				.doc(document.meta.id)
				.action(template.action, args);
			await onactiondone?.();
			toast({ message: template.label, variant: 'ok' });
			return true;
		} catch (e) {
			const banner = toBannerError(e);
			error =
				banner.details.length > 0
					? `${banner.message}: ${banner.details.join('; ')}`
					: banner.message;
			return false;
		} finally {
			busy = false;
		}
	}

	async function onclick(): Promise<void> {
		if (!action) return;
		if (template.confirm) {
			const ok = await confirm({
				title: template.label,
				message: template.confirm,
				confirmLabel: template.label,
				variant: template.variant === 'danger' ? 'danger' : 'default'
			});
			if (!ok) return;
		}
		const needsArgs = action.args.some((a) => a.required);
		if (needsArgs) {
			error = null;
			argsOpen = true;
			return;
		}
		await runAction({});
	}

	async function submitArgs(args: Record<string, unknown>): Promise<boolean> {
		const ok = await runAction(args);
		if (ok) argsOpen = false;
		return ok;
	}
</script>

{#if visible && !unrenderable}
	<div class="dvt-action" {...rest}>
		<Button variant={template.variant ?? 'secondary'} size="sm" disabled={busy} {onclick}>
			{template.label}
		</Button>
		{#if error}
			<AlertBanner message={error} dismissable onDismiss={() => (error = null)} />
		{/if}
	</div>

	<ActionArgsDialog
		bind:open={argsOpen}
		{action}
		driver={driver as never}
		domain={def?.domain ?? ''}
		onsubmit={submitArgs}
	/>
{/if}

<style>
	.dvt-action {
		display: flex;
		flex-direction: column;
		gap: 8px;
		align-items: flex-start;
	}
</style>
