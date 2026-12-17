// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { canonicalActions } from './appGrantsMapping';
import type { AppGrant } from './appTypes';

/** Counts shown by the Overview Access card. */
export interface AppGrantsSummary {
	/** Distinct qualified doctype targets. */
	doctypes: number;
	/** Distinct domains with their doctype count, largest first. */
	domains: { domain: string; count: number }[];
	/** Distinct canonical action names across every grant. */
	actions: number;
}

export function summarizeAppGrants(grants: AppGrant[] | undefined): AppGrantsSummary {
	const targets = new Map<string, string>();
	const actions = new Set<string>();

	for (const grant of grants ?? []) {
		const target = grant?.target?.trim();
		if (!target) continue;
		const dot = target.indexOf('.');
		const domain = (dot === -1 ? target : target.slice(0, dot)).toLowerCase();
		targets.set(target.toLowerCase(), domain);
		for (const action of canonicalActions(grant.actions ?? [])) {
			actions.add(action.name);
		}
	}

	const counts = new Map<string, number>();
	for (const domain of targets.values()) {
		counts.set(domain, (counts.get(domain) ?? 0) + 1);
	}
	const domains = [...counts.entries()]
		.map(([domain, count]) => ({ domain, count }))
		.sort((a, b) => b.count - a.count || a.domain.localeCompare(b.domain));

	return { doctypes: targets.size, domains, actions: actions.size };
}

/** Display label for a domain id in the summary chip. */
export function domainLabel(domain: string): string {
	return domain ? domain.charAt(0).toUpperCase() + domain.slice(1) : domain;
}
