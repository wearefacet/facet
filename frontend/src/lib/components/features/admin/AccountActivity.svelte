<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { Activity } from '@lucide/svelte';
	import RelativeTime from '$lib/components/primitives/data/RelativeTime.svelte';
	import { errorMessage } from '$lib/datasource/bannerError.js';
	import type { DataDriver } from '$lib/datasource/driver.js';
	import { listAccountActivity, type ActivityEvent } from './accountActivity.js';
	import * as m from '$lib/paraglide/messages';

	/**
	 * Account activity (operator view) — the account's `iam.LoginEvent` rows,
	 * newest first. Renders the body only: the host surface (the account detail
	 * page) owns the section chrome. The read goes through the standard
	 * DataSource list route filtered on `account_id`.
	 */

	let {
		driver,
		/** The account whose activity is listed (`iam.Account` projection id). */
		accountId,
		/** Injectable reader — stories and tests pass a stub here. */
		listEvents = listAccountActivity
	}: {
		driver: DataDriver;
		accountId: string;
		listEvents?: typeof listAccountActivity;
	} = $props();

	let events = $state<ActivityEvent[] | null>(null);
	let loadError = $state<string | undefined>(undefined);

	// Initial load — `events` / `loadError` are not read inside, so the effect
	// cannot loop. Re-runs when the account changes.
	$effect(() => {
		void accountId;
		void refresh();
	});

	async function refresh() {
		loadError = undefined;
		try {
			events = await listEvents(driver, accountId);
		} catch (e) {
			loadError = errorMessage(e, m.account_activity_empty());
		}
	}

	/** `password_reset_requested` → `Password reset requested`. */
	function eventLabel(event: string): string {
		if (!event) return '—';
		const spaced = event.replace(/_/g, ' ');
		return spaced.charAt(0).toUpperCase() + spaced.slice(1);
	}
</script>

{#if loadError}
	<p class="alert" role="alert">{loadError}</p>
{:else if events === null}
	<p class="muted">{m.common_loading()}</p>
{:else if events.length === 0}
	<div class="empty">
		<Activity size={20} stroke-width={1.8} />
		<p>{m.account_activity_empty()}</p>
	</div>
{:else}
	<ul class="event-list">
		{#each events as e (e.id)}
			<li class="event-row">
				<span class="event-chip">{eventLabel(e.event)}</span>
				<span class="event-details" title={e.details ?? undefined}>{e.details ?? ''}</span>
				<span class="event-time"><RelativeTime date={e.createdAt} /></span>
			</li>
		{/each}
	</ul>
{/if}

<style>
	.event-list {
		list-style: none;
		margin: 0;
		padding: 0;
		border-top: 1px solid var(--border);
	}

	.event-row {
		display: flex;
		align-items: baseline;
		gap: 14px;
		padding: 11px 0;
		border-bottom: 1px solid var(--border);
	}

	.event-chip {
		flex: none;
		width: 200px;
		font-size: 12px;
		font-weight: 600;
		color: var(--text);
	}

	.event-details {
		flex: 1;
		min-width: 0;
		font-family: var(--font-mono);
		font-size: 11.5px;
		color: var(--text-3);
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.event-time {
		flex: none;
		font-size: 12px;
		color: var(--text-3);
	}

	.empty {
		display: flex;
		align-items: center;
		gap: 10px;
		padding: 18px 0 6px;
		color: var(--text-3);
		font-size: 13px;
	}

	.empty p {
		margin: 0;
	}

	.muted {
		font-size: 13px;
		color: var(--text-3);
		margin: 14px 0 0;
	}

	.alert {
		font-size: 13px;
		margin: 14px 0 0;
		color: var(--danger);
		background: var(--danger-weak);
		border: 1px solid var(--danger);
		border-radius: var(--r);
		padding: 10px 12px;
	}

	@media (max-width: 760px) {
		.event-chip {
			width: 140px;
		}
	}
</style>
