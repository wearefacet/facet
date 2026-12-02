<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import NotificationPanel from './NotificationPanel.svelte';
	import type { NotificationItem } from './NotificationPanel.svelte';
	import {
		isNotificationPanelOpen,
		getNotificationItems,
		getUnreadCount,
		hasMoreNotifications,
		closeNotificationPanel,
		loadMoreNotifications,
		markNotificationRead,
		markAllNotificationsRead,
		fireNotificationAction
	} from '$lib/notifications.svelte';
	import { isTypingTarget } from '$lib/shortcuts.svelte';

	/** DOM id of the Topbar bell — the panel's anchor and its one "inside"
	 *  control. Every shell that renders the bell passes this id to `Topbar`
	 *  through `AppShell`. */
	const BELL_ID = 'topbar-notifications-bell';

	let {
		onnavigate,
		ondownload
	}: {
		/** Called after the row is closed and marked read; the host keeps the
		 *  store free of SvelteKit, so the navigation is the caller's job. */
		onnavigate: (item: NotificationItem) => Promise<void> | void;
		/** Called after a download row is closed and marked read; the caller
		 *  owns the browser side of the download (the backend answers with an
		 *  attachment, so the page stays). */
		ondownload?: (item: NotificationItem) => Promise<void> | void;
	} = $props();

	// The store owns data + open state; the host owns the fixed positioning
	// and the open flow: close, mark read, then hand over to navigation.
	async function handleOpen(item: NotificationItem): Promise<void> {
		closeNotificationPanel();
		await markNotificationRead(item);
		await onnavigate(item);
	}

	// The download flow mirrors the open flow: the click consumes the row
	// (close + mark read) before the caller triggers the download.
	async function handleDownload(item: NotificationItem): Promise<void> {
		closeNotificationPanel();
		await markNotificationRead(item);
		await ondownload?.(item);
	}

	// Escape closes the panel, like the ✕ and an outside click. A handler
	// inside a field owns Escape natively, and an already-handled event is
	// left alone (the peek drawer, the command palette).
	function handleKeydown(event: KeyboardEvent): void {
		if (event.key !== 'Escape' || event.defaultPrevented) return;
		if (!isNotificationPanelOpen()) return;
		if (isTypingTarget(event.target)) return;
		closeNotificationPanel();
	}

	// An outside click closes the panel too. The pointer-down capture fires
	// before the bell's click: a click on the bell would otherwise close the
	// panel here and immediately re-open it in the toggle. Clicks on the bell
	// or inside the panel are left to their own handlers.
	// svelte-ignore non_reactive_update -- the refs are read inside the
	// pointer handler, never in the template.
	let bell: HTMLElement | null = null;
	// svelte-ignore non_reactive_update
	let panel: HTMLElement | null = null;

	function handlePointerDown(event: PointerEvent): void {
		if (!isNotificationPanelOpen()) return;
		const target = event.target;
		if (!(target instanceof Node)) return;
		bell ??= document.getElementById(BELL_ID);
		if (panel?.contains(target) || bell?.contains(target)) return;
		closeNotificationPanel();
	}
</script>

<svelte:window onkeydown={handleKeydown} onpointerdowncapture={handlePointerDown} />

{#if isNotificationPanelOpen()}
	<!-- Anchored to the Topbar bell (the `top` grid row is 56px tall).
		Fixed positioning keeps the panel out of AppShell's
		overflow:hidden main area. -->
	<div style="position: fixed; top: 64px; right: 18px; z-index: 60;" bind:this={panel}>
		<NotificationPanel
			notifications={getNotificationItems()}
			more={hasMoreNotifications()}
			unreadCount={getUnreadCount()}
			onaction={fireNotificationAction}
			ondownload={handleDownload}
			onopen={handleOpen}
			onmarkallread={markAllNotificationsRead}
			onclose={closeNotificationPanel}
			onloadmore={loadMoreNotifications}
		/>
	</div>
{/if}
