// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Assistant window persistence for the chat package.
 *
 * The floating assistant is a collapsible window; its state persists in
 * session storage. The expanded window position persists in localStorage
 * under `facet.assistant.app.win-x` / `facet.assistant.app.win-y`, so it
 * survives a remount and a reload; the component clamps a restored position
 * into the live viewport, so a value saved on a larger monitor can never
 * strand the window off-screen. The collapsed bar persists its position and
 * width (session storage), so the bar reopens where the user left it.
 *
 * Keys are package-owned (`facet.assistant.app.*`) so they can never collide
 * with the main application's own assistant (`facet.assistant.*`): both can
 * live in the same browser without reading each other's state.
 */

const STORAGE_KEY_OPEN = 'facet.assistant.app.open';
const STORAGE_KEY_COLLAPSED = 'facet.assistant.app.collapsed';
const STORAGE_KEY_MAXIMIZED = 'facet.assistant.app.maximized';
const STORAGE_KEY_RAIL_WIDTH = 'facet.assistant.app.rail-width';
const STORAGE_KEY_WIDTH = 'facet.assistant.app.width';
const STORAGE_KEY_HEIGHT = 'facet.assistant.app.height';
const STORAGE_KEY_BAR_X = 'facet.assistant.app.bar-x';
const STORAGE_KEY_BAR_Y = 'facet.assistant.app.bar-y';
const STORAGE_KEY_BAR_WIDTH = 'facet.assistant.app.bar-width';
const STORAGE_KEY_WIN_X = 'facet.assistant.app.win-x';
const STORAGE_KEY_WIN_Y = 'facet.assistant.app.win-y';
const STORAGE_KEY_CONV_COLLAPSED = 'facet.assistant.app.conversations-collapsed';

/**
 * Reads a boolean from sessionStorage. SSR-safe (no `window` on the
 * server) and access-safe (storage may be disabled in private mode —
 * any exception is swallowed and the default returned).
 */
function readBool(key: string, fallback: boolean): boolean {
	if (typeof window === 'undefined') return fallback;
	try {
		const v = window.sessionStorage.getItem(key);
		if (v === null) return fallback;
		return v === 'true';
	} catch {
		return fallback;
	}
}

/**
 * Writes a boolean to sessionStorage. Access-safe; failures (private mode,
 * quota) are silently dropped — the in-memory state still wins the UI.
 */
function writeBool(key: string, value: boolean): void {
	if (typeof window === 'undefined') return;
	try {
		window.sessionStorage.setItem(key, value ? 'true' : 'false');
	} catch {
		/* swallow */
	}
}

/**
 * Reads a number from sessionStorage. SSR-safe and access-safe (returns the
 * fallback when storage is unavailable or the stored value is not a finite
 * number within `[min, max]`, so a corrupt or out-of-range value never breaks
 * the layout).
 */
function readNumber(key: string, fallback: number, min: number, max: number): number {
	if (typeof window === 'undefined') return fallback;
	try {
		const v = window.sessionStorage.getItem(key);
		if (v === null) return fallback;
		const n = Number(v);
		if (!Number.isFinite(n)) return fallback;
		return Math.max(min, Math.min(max, n));
	} catch {
		return fallback;
	}
}

function writeNumber(key: string, value: number): void {
	if (typeof window === 'undefined') return;
	try {
		window.sessionStorage.setItem(key, String(value));
	} catch {
		/* swallow */
	}
}

/**
 * Reads a stored number that may be unset. Returns `null` when the key is
 * absent or the stored value is not a finite number — the caller then
 * keeps its computed default. SSR-safe and access-safe.
 */
function readNumberOrNull(key: string): number | null {
	if (typeof window === 'undefined') return null;
	try {
		const v = window.sessionStorage.getItem(key);
		if (v === null) return null;
		const n = Number(v);
		return Number.isFinite(n) ? n : null;
	} catch {
		return null;
	}
}

/**
 * Reads a string from sessionStorage. SSR-safe and access-safe (returns the
 * fallback when storage is unavailable). An empty stored value reads as
 * the fallback — a cleared draft and an absent draft are the same state.
 */
function readString(key: string, fallback: string): string {
	if (typeof window === 'undefined') return fallback;
	try {
		const v = window.sessionStorage.getItem(key);
		return v === null ? fallback : v;
	} catch {
		return fallback;
	}
}

/** Writes a string to sessionStorage. Access-safe; failures are dropped. */
function writeString(key: string, value: string): void {
	if (typeof window === 'undefined') return;
	try {
		window.sessionStorage.setItem(key, value);
	} catch {
		/* swallow */
	}
}

/** Removes one assistant sessionStorage key. Access-safe. */
function removeKey(key: string): void {
	if (typeof window === 'undefined') return;
	try {
		window.sessionStorage.removeItem(key);
	} catch {
		/* storage disabled — nothing to clear */
	}
}

/**
 * Reads a number from localStorage. SSR-safe and access-safe; returns `null`
 * when the key is absent or the stored value is not a finite number — the
 * caller then keeps its computed default.
 */
function readLocalNumberOrNull(key: string): number | null {
	if (typeof window === 'undefined') return null;
	try {
		const v = window.localStorage.getItem(key);
		if (v === null) return null;
		const n = Number(v);
		return Number.isFinite(n) ? n : null;
	} catch {
		return null;
	}
}

/** Writes a number to localStorage. Access-safe; failures are dropped. */
function writeLocalNumber(key: string, value: number): void {
	if (typeof window === 'undefined') return;
	try {
		window.localStorage.setItem(key, String(value));
	} catch {
		/* swallow */
	}
}

/**
 * Composer draft key prefix. The full key is
 * `facet.assistant.app.draft.<conversationId>`; the no-conversation draft
 * (typed before the first send creates one) uses the `new` sentinel. A draft
 * is per conversation so switching rows never bleeds one conversation's text
 * into another.
 */
const DRAFT_KEY_PREFIX = 'facet.assistant.app.draft.';
const DRAFT_KEY_NEW = `${DRAFT_KEY_PREFIX}new`;

function draftKey(conversationId: string | null): string {
	return conversationId ? `${DRAFT_KEY_PREFIX}${conversationId}` : DRAFT_KEY_NEW;
}

/** Reads the persisted composer draft of a conversation (or of the
 * not-yet-created conversation when `conversationId` is `null`). Empty when
 * none was typed. */
export function readAssistantDraft(conversationId: string | null): string {
	return readString(draftKey(conversationId), '');
}

/** Persists the composer draft. An empty value clears the key — a sent or
 * wiped message leaves nothing behind. */
export function writeAssistantDraft(conversationId: string | null, value: string): void {
	const key = draftKey(conversationId);
	if (value) writeString(key, value);
	else removeKey(key);
}

/** Clears the composer draft of a conversation after a successful send. */
export function clearAssistantDraft(conversationId: string | null): void {
	removeKey(draftKey(conversationId));
}

/**
 * Reads the persisted open state of the floating window. Defaults to
 * **open**: a host that mounts the element explicitly asked for the
 * assistant, so the window is visible until the user (or the host, through
 * the element's `close()`) closes it — and only a close persists `false`.
 */
export function readAssistantOpen(): boolean {
	return readBool(STORAGE_KEY_OPEN, true);
}

export function writeAssistantOpen(value: boolean): void {
	writeBool(STORAGE_KEY_OPEN, value);
}

export function readAssistantCollapsed(): boolean {
	return readBool(STORAGE_KEY_COLLAPSED, false);
}

export function writeAssistantCollapsed(value: boolean): void {
	writeBool(STORAGE_KEY_COLLAPSED, value);
}

/**
 * Whether the conversation rail inside the chat panel is hidden. Persisted so
 * the user's chosen layout survives a reload.
 */
export function readAssistantConvCollapsed(): boolean {
	return readBool(STORAGE_KEY_CONV_COLLAPSED, false);
}

export function writeAssistantConvCollapsed(value: boolean): void {
	writeBool(STORAGE_KEY_CONV_COLLAPSED, value);
}

export function readAssistantMaximized(): boolean {
	return readBool(STORAGE_KEY_MAXIMIZED, false);
}

export function writeAssistantMaximized(value: boolean): void {
	writeBool(STORAGE_KEY_MAXIMIZED, value);
}

/** Conversation-rail width range (px). Kept tight so the rail never crowds the
 * chat column or collapses below a usable list width. */
export const RAIL_WIDTH_MIN = 160;
export const RAIL_WIDTH_MAX = 380;
export const RAIL_WIDTH_DEFAULT = 200;

export function readAssistantRailWidth(): number {
	return readNumber(STORAGE_KEY_RAIL_WIDTH, RAIL_WIDTH_DEFAULT, RAIL_WIDTH_MIN, RAIL_WIDTH_MAX);
}

export function writeAssistantRailWidth(value: number): void {
	writeNumber(STORAGE_KEY_RAIL_WIDTH, value);
}

/** Floating-window size range (px). MIN keeps the layout usable; MAX caps the
 * window so it never exceeds the viewport — clamped at read time against the
 * live viewport, so a size saved on a large monitor never overflows a smaller
 * one on the next session. */
export const WIN_WIDTH_MIN = 320;
export const WIN_HEIGHT_MIN = 240;
export const WIN_WIDTH_DEFAULT = 420;
export const WIN_HEIGHT_DEFAULT = 560;

export function readAssistantWidth(): number {
	return readNumber(STORAGE_KEY_WIDTH, WIN_WIDTH_DEFAULT, WIN_WIDTH_MIN, Infinity);
}

export function writeAssistantWidth(value: number): void {
	writeNumber(STORAGE_KEY_WIDTH, value);
}

export function readAssistantHeight(): number {
	return readNumber(STORAGE_KEY_HEIGHT, WIN_HEIGHT_DEFAULT, WIN_HEIGHT_MIN, Infinity);
}

export function writeAssistantHeight(value: number): void {
	writeNumber(STORAGE_KEY_HEIGHT, value);
}

/** Collapsed-bar geometry (px). The bar keeps the 40 px header height; only
 * its position and width move. WIDTH_MIN keeps the title and the header
 * buttons readable; there is no fixed maximum — the component clamps the
 * rendered geometry against the live viewport. */
export const BAR_WIDTH_MIN = 200;

/**
 * Reads the persisted collapsed-bar position axis. `null` = unset — the
 * bar then starts docked at the bottom edge, at the floating window's x.
 */
export function readAssistantBarX(): number | null {
	return readNumberOrNull(STORAGE_KEY_BAR_X);
}

export function writeAssistantBarX(value: number): void {
	writeNumber(STORAGE_KEY_BAR_X, value);
}

export function readAssistantBarY(): number | null {
	return readNumberOrNull(STORAGE_KEY_BAR_Y);
}

export function writeAssistantBarY(value: number): void {
	writeNumber(STORAGE_KEY_BAR_Y, value);
}

/** Expanded-window position (px). Persists in localStorage, so the window
 * reopens where the user left it — after a remount and after a reload. The
 * component clamps a restored position into the live viewport before use. */
export function readAssistantWinX(): number | null {
	return readLocalNumberOrNull(STORAGE_KEY_WIN_X);
}

export function writeAssistantWinX(value: number): void {
	writeLocalNumber(STORAGE_KEY_WIN_X, value);
}

export function readAssistantWinY(): number | null {
	return readLocalNumberOrNull(STORAGE_KEY_WIN_Y);
}

export function writeAssistantWinY(value: number): void {
	writeLocalNumber(STORAGE_KEY_WIN_Y, value);
}

/** Reads the persisted collapsed-bar width. `null` = unset — the bar then
 * inherits the floating window's width. A stored width clamps up to
 * `BAR_WIDTH_MIN`, so a corrupt value never shrinks the bar unreadable. */
export function readAssistantBarWidth(): number | null {
	const v = readNumberOrNull(STORAGE_KEY_BAR_WIDTH);
	if (v === null) return null;
	return Math.max(BAR_WIDTH_MIN, v);
}

export function writeAssistantBarWidth(value: number): void {
	writeNumber(STORAGE_KEY_BAR_WIDTH, value);
}

/** Removes every persisted assistant key. Tests call this before mounting an
 * element so a suite never inherits window state from an earlier run. Draft
 * keys carry a per-conversation suffix, so they are swept by prefix. */
export function clearAssistantStorage(): void {
	if (typeof window === 'undefined') return;
	for (const key of [
		STORAGE_KEY_OPEN,
		STORAGE_KEY_COLLAPSED,
		STORAGE_KEY_MAXIMIZED,
		STORAGE_KEY_RAIL_WIDTH,
		STORAGE_KEY_WIDTH,
		STORAGE_KEY_HEIGHT,
		STORAGE_KEY_BAR_X,
		STORAGE_KEY_BAR_Y,
		STORAGE_KEY_BAR_WIDTH,
		STORAGE_KEY_CONV_COLLAPSED
	]) {
		removeKey(key);
	}
	try {
		const drafts: string[] = [];
		for (let i = 0; i < window.sessionStorage.length; i++) {
			const key = window.sessionStorage.key(i);
			if (key?.startsWith(DRAFT_KEY_PREFIX)) drafts.push(key);
		}
		for (const key of drafts) window.sessionStorage.removeItem(key);
	} catch {
		/* storage disabled — nothing to clear */
	}
	// The expanded-window position lives in localStorage (it outlives the
	// session) — sweep it separately.
	try {
		window.localStorage.removeItem(STORAGE_KEY_WIN_X);
		window.localStorage.removeItem(STORAGE_KEY_WIN_Y);
	} catch {
		/* storage disabled — nothing to clear */
	}
}
