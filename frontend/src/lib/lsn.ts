// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Read-after-write consistency for read replicas (browser).
 *
 * The server may serve reads from a lagging replica. To never show stale
 * data after a write, or after an event that reports a change, the app keeps
 * the highest WAL position (`LSN`, `X/Y` hex) it has seen and echoes it on
 * every API request as `X-Facet-Min-LSN`. The server then waits for the
 * replica to replay at least that far, or falls back to the primary.
 *
 * Positions compare numerically, never as strings (`9/0` is less than
 * `10/0`), so they are kept as `bigint`.
 *
 * The state is module-level and per browser tab. `apiFetch` and the
 * WebSocket client guard every read and write on `typeof window`, so the
 * server (SSR) never touches it — module state is shared across SSR requests
 * and must stay inert there.
 */

/** The highest WAL position seen this tab; `0n` means none yet. */
let maxSeenLsn = 0n;

/** Parses an `X/Y` hex position to a `bigint`, or `null` when malformed. */
export function parseLsn(lsn: string): bigint | null {
	const parts = lsn.split('/');
	if (parts.length !== 2) {
		return null;
	}
	const [hiText, loText] = parts;
	if (hiText === '' || loText === '') {
		return null;
	}
	try {
		const hi = BigInt('0x' + hiText);
		const lo = BigInt('0x' + loText);
		// Mirror the server: each half is 32 bits, so a value always round-trips.
		if (hi < 0n || hi > 0xffffffffn || lo < 0n || lo > 0xffffffffn) {
			return null;
		}
		return (hi << 32n) | lo;
	} catch {
		return null;
	}
}

/** Renders a `bigint` position back to the `X/Y` upper-hex form. */
export function formatLsn(value: bigint): string {
	const hi = (value >> 32n).toString(16).toUpperCase();
	const lo = (value & 0xffffffffn).toString(16).toUpperCase();
	return `${hi}/${lo}`;
}

/** Records a position seen on a write response or an event frame. */
export function observeLsn(lsn: string | null | undefined): void {
	if (!lsn) {
		return;
	}
	const value = parseLsn(lsn);
	if (value !== null && value > maxSeenLsn) {
		maxSeenLsn = value;
	}
}

/** The current `X-Facet-Min-LSN` value, or `null` when nothing was seen. */
export function currentMinLsn(): string | null {
	return maxSeenLsn > 0n ? formatLsn(maxSeenLsn) : null;
}

/** Clears the tracked position. */
export function resetLsn(): void {
	maxSeenLsn = 0n;
}
