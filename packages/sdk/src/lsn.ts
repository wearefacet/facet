// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Read-after-write consistency for read replicas.
 *
 * The server may serve reads from a lagging replica. To never show stale
 * data after a write, or after an event that reports a change, the client
 * keeps the highest WAL position (`LSN`, `X/Y` hex) it has seen and echoes it
 * on every read as `X-Facet-Min-LSN`. The server then waits for the replica
 * to replay at least that far, or falls back to the primary.
 *
 * Positions compare numerically, never as strings (`9/0` is less than
 * `10/0`), so they are kept as `bigint`.
 *
 * The position lives on an `LsnTracker`, one per client — never module-global.
 * Two clients in one process (a server-side SDK serving several users) then
 * keep separate watermarks, so one user's writes never make another user's
 * reads wait on the replica. A custom pipeline creates its own tracker and
 * passes it in `RequestOptions.lsn`.
 */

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

/**
 * The highest WAL position one client has seen, echoed as `X-Facet-Min-LSN`.
 * One tracker per client keeps the watermark from leaking across users when
 * the SDK runs server-side.
 */
export class LsnTracker {
	/** The highest position seen; `0n` means none yet. */
	private maxSeenLsn = 0n;

	/** Records a position seen on a write response or an event. */
	observe(lsn: string | null | undefined): void {
		if (!lsn) {
			return;
		}
		const value = parseLsn(lsn);
		if (value !== null && value > this.maxSeenLsn) {
			this.maxSeenLsn = value;
		}
	}

	/** The current `X-Facet-Min-LSN` value, or `null` when nothing was seen. */
	currentMinLsn(): string | null {
		return this.maxSeenLsn > 0n ? formatLsn(this.maxSeenLsn) : null;
	}

	/** Clears the tracked position. */
	reset(): void {
		this.maxSeenLsn = 0n;
	}
}
