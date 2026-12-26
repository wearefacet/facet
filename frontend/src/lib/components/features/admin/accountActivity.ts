// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

// Activity reader for the account detail page — the account's `iam.LoginEvent`
// rows, newest first. `iam.LoginEvent` is an ordinary append-only doctype, so
// the read goes through the standard DataSource list route filtered on
// `account_id` (no bespoke endpoint).

import type { DataDriver } from '$lib/datasource/driver.js';

/** One `iam.LoginEvent` row, projected for the activity timeline. */
export interface ActivityEvent {
	id: string;
	/** The event enum value (`login`, `logout`, `lockout`, …). */
	event: string;
	/** Free-text detail (IP, user agent, reason); null when empty. */
	details: string | null;
	/** RFC-3339 UTC creation instant. */
	createdAt: string;
}

interface LoginEventContent {
	event?: string;
	details?: string;
}

/** Reads the account's recent activity, newest first (capped at 50 rows). */
export async function listAccountActivity(
	driver: DataDriver,
	accountId: string
): Promise<ActivityEvent[]> {
	const res = await driver
		.domain('iam')
		.doctype<LoginEventContent>('LoginEvent')
		.list({ filters: { account_id: accountId }, sort: ['-created_at'], items: 50 });
	return res.data.map((row) => ({
		id: row.meta.id,
		event: String(row.data.event ?? ''),
		details: row.data.details ? String(row.data.details) : null,
		createdAt: row.meta.created_at
	}));
}
