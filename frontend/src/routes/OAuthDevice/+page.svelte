<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<!--
	OAuth device approval page (RFC 8628 user-agent steps).

	Step machine: enter the code → lookup → consent (role election with the
	requester warning) → approve or deny → terminal result. A visitor with
	no session never reaches the step machine: the SSR hook bounces the page
	load to `/Login?redirectTo=/OAuthDevice?user_code=…`, and a session that
	dies mid-flow gets the same treatment from `apiFetch`'s 401 recovery —
	the current URL carries the code, so the pre-fill survives the login
	round-trip.
-->
<script lang="ts">
	import * as m from '$lib/paraglide/messages';
	import DeviceApprovalScreen from '$lib/components/features/auth/DeviceApprovalScreen.svelte';
	import { apiFetch } from '$lib/session.svelte';
	import type {
		ConsentScreen as ConsentScreenData,
		DeviceLookup
	} from '$lib/components/features/auth/oauthTypes';

	let { data } = $props();

	type Step = 'enter' | 'consent' | 'approved' | 'denied';

	let step = $state<Step>('enter');
	let loading = $state(false);
	// Inline message for the code-entry step: the lookup outcome, or a failed
	// approve/deny that returns the user to the code.
	let entryError = $state<string | null>(null);
	// The normalized code of the current device request — the approve/deny
	// bodies carry it, and a failed decision pre-fills the entry step with it.
	let code = $state<string | null>(null);
	let consent = $state<ConsentScreenData | null>(null);
	// Requester disclosure from the lookup — drives the warning block.
	let deviceInfo = $state<DeviceLookup | null>(null);

	// Entry pre-fill: the last attempted code wins (a failed decision re-enters
	// the step), else the URL param.
	const initialCode = $derived(code ?? data.userCode ?? '');

	// The warning composes from the requester disclosure. Each message is the
	// whole text — no key concatenation (word order differs per locale).
	const warning = $derived.by(() => {
		if (!deviceInfo) return null;
		if (deviceInfo.requester_ip && deviceInfo.requester_ua) {
			return m.apps_device_warning_full({
				ip: deviceInfo.requester_ip,
				ua: deviceInfo.requester_ua
			});
		}
		if (deviceInfo.requester_ip) {
			return m.apps_device_warning_ip({ ip: deviceInfo.requester_ip });
		}
		return m.apps_device_warning_unknown();
	});

	function slowDownMessage(retryAfter: string | null): string {
		const seconds = Number(retryAfter);
		if (retryAfter !== null && Number.isFinite(seconds) && seconds > 0) {
			return m.apps_device_slow_down_retry({ seconds: Math.ceil(seconds) });
		}
		return m.apps_device_slow_down();
	}

	async function handleLookup(submitted: string) {
		loading = true;
		entryError = null;
		code = submitted;
		try {
			const res = await apiFetch('/OAuth/device/lookup', {
				method: 'POST',
				headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
				body: JSON.stringify({ user_code: submitted })
			});
			// A 401 here means the refresh failed and `apiFetch` already sent the
			// browser to the login flow — nothing left to render.
			if (res.status === 401) return;
			if (res.status === 429) {
				entryError = slowDownMessage(res.headers.get('Retry-After'));
				return;
			}
			if (res.status === 404) {
				// Unknown, expired, or already-used code — one body for all.
				entryError = m.apps_device_code_rejected();
				return;
			}
			if (!res.ok) {
				entryError = m.apps_request_failed();
				return;
			}
			const body = (await res.json()) as DeviceLookup;
			deviceInfo = body;
			consent = {
				app: body.app,
				roles: body.roles,
				ineligible_roles: body.ineligible_roles,
				state: null,
				requested_scope: null
			};
			step = 'consent';
		} catch {
			entryError = m.apps_request_failed();
		} finally {
			loading = false;
		}
	}

	// Approve and deny share one shape: a 204 moves to the matching result;
	// every other outcome returns to the code entry with the reason inline.
	async function handleDecide(path: string, body: Record<string, string>, success: Step) {
		loading = true;
		try {
			const res = await apiFetch(path, {
				method: 'POST',
				headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
				body: JSON.stringify(body)
			});
			// A 401 here means `apiFetch` already redirected to the login flow.
			if (res.status === 401) return;
			if (res.status === 204) {
				step = success;
				return;
			}
			if (res.status === 404) entryError = m.apps_device_code_rejected();
			else if (res.status === 409) entryError = m.apps_device_already_decided();
			else if (res.status === 422) entryError = m.apps_device_role_invalid();
			else entryError = m.apps_request_failed();
			step = 'enter';
		} catch {
			entryError = m.apps_request_failed();
			step = 'enter';
		} finally {
			loading = false;
		}
	}

	function handleApprove(choice: { role_id: string }) {
		if (!code) return;
		return handleDecide(
			'/OAuth/device/approve',
			{ user_code: code, role: choice.role_id },
			'approved'
		);
	}

	function handleDeny() {
		if (!code) return;
		return handleDecide('/OAuth/device/deny', { user_code: code }, 'denied');
	}
</script>

<svelte:head>
	<title>{m.apps_device_page_title()}</title>
</svelte:head>

<DeviceApprovalScreen
	{step}
	{initialCode}
	{loading}
	error={entryError}
	{consent}
	{warning}
	onsubmit={handleLookup}
	onapprove={handleApprove}
	ondeny={handleDeny}
/>
