// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

/**
 * Marketplace-package API client — the thin wrapper over the package
 * concern's routes (`GET /Api/core/Package/catalog`,
 * `GET /Api/core/Package/catalog/:name/readme`,
 * `POST /Api/core/Package/plan`, `POST /Api/core/Package/install`,
 * `POST /Api/core/Package/:name/upgrade`,
 * `POST /Api/core/Package/:name/uninstall`,
 * `GET /Api/core/Package/install/:job_id`).
 *
 * Pure logic, no framework imports: every function takes an injectable
 * `fetchImpl`, so the plan request, the enqueue body, and the status-poll
 * engine are testable in Vitest's node project without a browser or module
 * state. Components pass `apiFetch` (which carries token refresh / 401
 * recovery).
 *
 * Two install sources — and, for the upgrade, the same pair: an upload
 * (the `.facet-pkg` archive bytes in the request body, the publisher's
 * base64 signature in the `signature` query parameter) and the registry (a
 * JSON `{name, version}` body — the backend fetches the archive and
 * verifies sha256 + signature itself). The rename and role choices ride
 * the query string for uploads and the JSON body for the registry path.
 */

import * as m from '$lib/paraglide/messages';

/** One app in the plan: the slug plus the count of required rights the
 *  app's grants carry (null when the backend does not say — older plan
 *  answers carry the slugs only). */
export interface PackageApp {
	slug: string;
	rights: number | null;
}

/** The plan response, normalised — what the review step renders. */
export interface PackagePlan {
	manifest: {
		name: string;
		version: string;
		title: string;
		publisher: string | null;
	};
	/** The domain pairs: `provided` is the package's name, `target` the name
	 *  it lands under (the editable rename). */
	domains: { provided: string; target: string }[];
	/** The qualified doctypes the package's bundles declare. */
	doctypes: string[];
	/** The role templates the package installs. */
	role_templates: string[];
	/** The suggested roles the package offers (the caller ticks a subset). */
	offered_roles: string[];
	/** The apps the package registers, with their required-rights counts. */
	apps: PackageApp[];
	/** The seed reference rows the package creates. */
	seed_documents: number;
	/** The required Facet range from the manifest (absent → empty). */
	facet: string;
	/** The build's own Facet version, echoed by the plan route so the
	 *  requirements card can say "You run {version}." (older backends
	 *  omit it → empty). */
	facet_version: string;
	/** The domains the manifest requires on the instance (absent → empty). */
	requires_domains: string[];
}

/** The `202` enqueue-mode body, normalised. */
export interface EnqueueResult {
	jobId: string;
	statusUrl: string;
	package: string;
	/** Absent on the uninstall enqueue — normalised to an empty string. */
	version: string;
}

/** The job status body, normalised. */
export interface PackageJobStatus {
	id: string;
	status: 'pending' | 'running' | 'succeeded' | 'failed';
	/** The job result — for an install, the counters report. */
	result?: Record<string, unknown> | null;
	/** The expected-failure message (a verify refusal, a denied gate, …). */
	error?: string | null;
	/** Structured refusal details on a failed install — one entry per broken
	 *  field (`{field?, message, code?}`). Empty or absent when the refusal
	 *  carries no field-level detail. */
	details?: ValidationDetail[] | null;
}

/** One structured validation error of a refused install. */
export interface ValidationDetail {
	field?: string;
	message: string;
	code?: string;
}

/** Install success report (`result` of a succeeded install job). */
export interface PackageInstallReport {
	name: string;
	version: string;
	domains: { provided: string; target: string; created: boolean }[];
	role_templates_created: number;
	role_templates_updated: number;
	role_templates_unchanged: number;
	roles_created: number;
	apps_created: number;
	deployments_created: number;
	seed_documents_created: number;
	surfaces: number;
}

// ── Catalog ────────────────────────────────────────────────────────────

/** One release in the enriched catalog answer: the version string plus the
 *  optional display metadata the index carries (release date YYYY-MM-DD,
 *  one-line note — empty when absent). */
export interface CatalogRelease {
	version: string;
	date: string;
	notes: string;
}

/** The optional per-package content counts the registry build derives from
 *  the manifest — the card's meta line. `null` when the index does not
 *  carry them. */
export interface CatalogContent {
	domains: number;
	role_templates: number;
	apps: number;
}

/** One catalog entry — a registry index package marked with the install
 *  state. `versions` are the registry's version strings; the download
 *  URLs and checksums stay server-side (the browser never fetches
 *  archives directly). The catalogue metadata (tags, license, repository,
 *  vendor marker, content counts) is optional — an index that does not
 *  carry it normalises to empty, and the UI hides the pieces it powers. */
export interface CatalogEntry {
	name: string;
	title: string;
	summary: string;
	publisher: string;
	readme_url: string;
	versions: string[];
	/** The versions with their optional date/notes, in index order. */
	releases: CatalogRelease[];
	tags: string[];
	license: string;
	repository: string;
	/** The registry's review marker: `true` — reviewed vendor,
	 *  `false` — community, `null` — the index does not say. */
	verified: boolean | null;
	site: string;
	content: CatalogContent | null;
	installed_version: string | null;
	installed_status: string | null;
}

/** The catalog route answer, normalised. `enabled: false` means no
 *  registry is configured — the UI hides the catalog section. */
export interface CatalogResponse {
	enabled: boolean;
	fetchedAt: string | null;
	packages: CatalogEntry[];
}

// ── Upgrade ────────────────────────────────────────────────────────────

/** One customized surface the upgrade would skip: the surface kind, its
 *  projection id, and whether the row was modified or deleted. */
export interface UpgradeDrift {
	kind: string;
	id: string;
	state: string;
}

/** One composed role affected by a role-template change
 *  (`RBAC::RoleTemplateImpact`). */
export interface UpgradeImpactRole {
	role: string;
	members: number;
	lines_added: unknown[];
	lines_removed: unknown[];
	tags_added: string[];
	tags_removed: string[];
	/** True when the change grants something the role does not hold today. */
	widens: boolean;
}

/** One role template's impact preview. */
export interface UpgradeImpactEntry {
	template: string;
	roles: UpgradeImpactRole[];
}

/** The upgrade dry-run plan, normalised — what the upgrade review renders. */
export interface UpgradePlan {
	installed_version: string;
	target_version: string;
	/** The fixed domain map (provided → live target). An upgrade cannot
	 *  rename. */
	domains: { provided: string; target: string }[];
	doctypes: string[];
	role_templates: string[];
	/** The apps the release registers, with their required-rights counts. */
	apps: PackageApp[];
	seed_documents: number;
	drift: UpgradeDrift[];
	template_impact: UpgradeImpactEntry[];
	/** Doctypes the live instance holds that the release drops — reported,
	 *  never deleted. */
	removed_doctypes: string[];
	/** Human-readable seed rows a confirmed partial upgrade skips — each
	 *  row's target doctype is customized and the row references fields the
	 *  kept definition does not have. Older responses omit the field. */
	seed_conflicts?: string[];
}

/** Upgrade success report (`result` of a succeeded upgrade job). */
export interface UpgradeReport {
	name: string;
	version: string;
	doctypes_created: number;
	doctypes_updated: number;
	doctypes_unchanged: number;
	role_templates_created: number;
	role_templates_updated: number;
	role_templates_unchanged: number;
	apps_updated: number;
	deployments_created: number;
	seed_documents_created: number;
	domain_documents_updated: number;
	/** The customized surfaces the upgrade skipped (partial mode). */
	skipped_surfaces: string[];
	surfaces: number;
	warnings: string[];
	/** `installed` or `partially_upgraded`. */
	status: string;
}

/** Uninstall success report (`result` of a succeeded uninstall job). */
export interface UninstallReport {
	name: string;
	domains_dropped: number;
	roles_detached: number;
	role_templates_deleted: number;
	apps_disabled: number;
	warnings: string[];
}

export type PollOutcome = { mode: 'resolved'; status: PackageJobStatus } | { mode: 'timeout' };

export type FetchImpl = (input: string, init?: RequestInit) => Promise<Response>;

/** The plan/install request options: the rename map and the ticked roles. */
export interface PackageOptions {
	into?: Record<string, string>;
	roles?: string[];
}

/** The registry install source — `{name, version}` resolves through the
 *  configured registry; the backend fetches and verifies the archive. */
export interface RegistrySource {
	name: string;
	version: string;
}

/** An API error with the backend's message and HTTP status. */
export class PackageClientError extends Error {
	status: number;

	constructor(status: number, message: string) {
		super(message);
		this.name = 'PackageClientError';
		this.status = status;
	}
}

async function parseError(response: Response): Promise<PackageClientError> {
	let message = m.packages_request_failed({ status: response.status });
	try {
		const body = await response.json();
		if (body && typeof body.error === 'string') message = body.error;
	} catch {
		/* non-JSON body — keep the default message */
	}
	return new PackageClientError(response.status, message);
}

// ── Query building ─────────────────────────────────────────────────────

/**
 * Encodes the options into the query string: `into` as comma-separated
 * `provided=target` pairs, `roles` as a comma-separated list — the CLI's
 * grammar, one `URLSearchParams` value each. The optional `signature` is
 * the publisher's base64 Ed25519 signature over the archive bytes (the
 * upload path's trust gate); it rides the same query string.
 */
export function packageOptionsQuery(opts?: PackageOptions, signature?: string): string {
	const params = new URLSearchParams();
	if (opts?.into) {
		const pairs = Object.entries(opts.into)
			.filter(([, target]) => target.trim() !== '')
			.map(([provided, target]) => `${provided}=${target.trim()}`);
		if (pairs.length > 0) params.set('into', pairs.join(','));
	}
	if (opts?.roles && opts.roles.length > 0) params.set('roles', opts.roles.join(','));
	const sig = signature?.trim();
	if (sig) params.set('signature', sig);
	const qs = params.toString();
	return qs ? `?${qs}` : '';
}

/** The upgrade/uninstall query string: the archive signature plus the
 *  route's boolean flags (`dry_run`, `allow_partial`). */
function packageActionQuery(
	signature: string | undefined,
	flags: Record<string, string> = {}
): string {
	const params = new URLSearchParams(flags);
	const sig = signature?.trim();
	if (sig) params.set('signature', sig);
	const qs = params.toString();
	return qs ? `?${qs}` : '';
}

// ── Plan (dry run) ─────────────────────────────────────────────────────

/** Uploads the archive for a dry run and returns the plan. */
export async function planPackage(
	fetchImpl: FetchImpl,
	archive: File,
	opts?: PackageOptions,
	signature?: string
): Promise<PackagePlan> {
	const response = await fetchImpl(
		`/Api/core/Package/plan${packageOptionsQuery(opts, signature)}`,
		{
			method: 'POST',
			headers: {
				// The route sniffs the zip magic bytes — the media type is not
				// consulted, so the upload goes out as opaque bytes.
				'Content-Type': 'application/octet-stream',
				'X-Requested-With': 'XMLHttpRequest'
			},
			body: archive
		}
	);
	if (!response.ok) throw await parseError(response);
	return normalisePlan(await response.json());
}

/** Plans a registry-sourced install: the JSON body names the package, the
 *  backend fetches the archive from the registry (sha256 + signature
 *  verified) and answers the same plan. */
export async function planRegistryPackage(
	fetchImpl: FetchImpl,
	source: RegistrySource,
	opts?: PackageOptions
): Promise<PackagePlan> {
	const response = await fetchImpl('/Api/core/Package/plan', {
		method: 'POST',
		headers: {
			'Content-Type': 'application/json',
			'X-Requested-With': 'XMLHttpRequest'
		},
		body: JSON.stringify(registryBody(source, opts))
	});
	if (!response.ok) throw await parseError(response);
	return normalisePlan(await response.json());
}

function normalisePlan(parsed: Record<string, unknown>): PackagePlan {
	const manifest = (parsed.manifest ?? {}) as Record<string, unknown>;
	return {
		manifest: {
			name: String(manifest.name ?? ''),
			version: String(manifest.version ?? ''),
			title: String(manifest.title ?? ''),
			publisher: typeof manifest.publisher === 'string' ? manifest.publisher : null
		},
		domains: asPairList(parsed.domains),
		doctypes: asStringList(parsed.doctypes),
		role_templates: asStringList(parsed.role_templates),
		offered_roles: asStringList(parsed.offered_roles),
		apps: asAppList(parsed.apps),
		seed_documents: typeof parsed.seed_documents === 'number' ? parsed.seed_documents : 0,
		facet: typeof parsed.facet === 'string' ? parsed.facet : '',
		facet_version: typeof parsed.facet_version === 'string' ? parsed.facet_version : '',
		requires_domains: asStringList(parsed.requires_domains)
	};
}

function asPairList(value: unknown): { provided: string; target: string }[] {
	if (!Array.isArray(value)) return [];
	return value
		.filter(
			(entry): entry is { provided: string; target: string } =>
				!!entry &&
				typeof entry === 'object' &&
				typeof (entry as { provided?: unknown }).provided === 'string' &&
				typeof (entry as { target?: unknown }).target === 'string'
		)
		.map((entry) => ({ provided: entry.provided, target: entry.target }));
}

/** Accepts both the object shape (`{slug, rights}`) and the legacy plain
 *  slug list — an older backend answers strings. */
function asAppList(value: unknown): PackageApp[] {
	if (!Array.isArray(value)) return [];
	return value
		.map((entry) => {
			if (typeof entry === 'string') return { slug: entry, rights: null };
			if (!entry || typeof entry !== 'object') return null;
			const slug = (entry as { slug?: unknown }).slug;
			if (typeof slug !== 'string') return null;
			const rights = (entry as { rights?: unknown }).rights;
			return { slug, rights: typeof rights === 'number' ? rights : null };
		})
		.filter((entry): entry is PackageApp => entry !== null);
}

function asStringList(value: unknown): string[] {
	if (!Array.isArray(value)) return [];
	return value.filter((entry): entry is string => typeof entry === 'string');
}

function registryBody(source: RegistrySource, opts?: PackageOptions): Record<string, unknown> {
	const body: Record<string, unknown> = { name: source.name, version: source.version };
	if (opts?.into && Object.keys(opts.into).length > 0) body.into = opts.into;
	if (opts?.roles && opts.roles.length > 0) body.roles = opts.roles;
	return body;
}

// ── Install enqueue ────────────────────────────────────────────────────

/** Uploads the archive and enqueues the install job. */
export async function enqueuePackageInstall(
	fetchImpl: FetchImpl,
	archive: File,
	opts?: PackageOptions,
	signature?: string
): Promise<EnqueueResult> {
	const response = await fetchImpl(
		`/Api/core/Package/install${packageOptionsQuery(opts, signature)}`,
		{
			method: 'POST',
			headers: {
				'Content-Type': 'application/octet-stream',
				'X-Requested-With': 'XMLHttpRequest'
			},
			body: archive
		}
	);
	if (!response.ok) throw await parseError(response);
	return normaliseEnqueue(await response.json());
}

/** Enqueues a registry-sourced install — the JSON body names the package,
 *  the backend fetches the archive. */
export async function enqueueRegistryInstall(
	fetchImpl: FetchImpl,
	source: RegistrySource,
	opts?: PackageOptions
): Promise<EnqueueResult> {
	const response = await fetchImpl('/Api/core/Package/install', {
		method: 'POST',
		headers: {
			'Content-Type': 'application/json',
			'X-Requested-With': 'XMLHttpRequest'
		},
		body: JSON.stringify(registryBody(source, opts))
	});
	if (!response.ok) throw await parseError(response);
	return normaliseEnqueue(await response.json());
}

function normaliseEnqueue(parsed: Record<string, unknown>): EnqueueResult {
	return {
		jobId: String(parsed.job_id ?? ''),
		statusUrl: String(parsed.status_url ?? ''),
		package: String(parsed.package ?? ''),
		version: typeof parsed.version === 'string' ? parsed.version : ''
	};
}

// ── Upgrade ────────────────────────────────────────────────────────────

/** Uploads the new release's archive for the dry run (`dry_run=true`) and
 *  returns the upgrade plan — the drift list, the template impact preview,
 *  and the doctypes the release drops. Refusals (version gate, name
 *  mismatch, unreadable archive) reject with the backend's message. */
export async function planPackageUpgrade(
	fetchImpl: FetchImpl,
	name: string,
	archive: File,
	signature?: string
): Promise<UpgradePlan> {
	const response = await fetchImpl(
		`/Api/core/Package/${encodeURIComponent(name)}/upgrade${packageActionQuery(signature, {
			dry_run: 'true'
		})}`,
		{
			method: 'POST',
			headers: {
				'Content-Type': 'application/octet-stream',
				'X-Requested-With': 'XMLHttpRequest'
			},
			body: archive
		}
	);
	if (!response.ok) throw await parseError(response);
	return normaliseUpgradePlan(await response.json());
}

/** Uploads the new release's archive and enqueues the upgrade job.
 *  `allowPartial` keeps customized surfaces (status
 *  `partially_upgraded`); without it the route answers `409` on drift. */
export async function enqueuePackageUpgrade(
	fetchImpl: FetchImpl,
	name: string,
	archive: File,
	opts?: { signature?: string; allowPartial?: boolean }
): Promise<EnqueueResult> {
	const flags: Record<string, string> = {};
	if (opts?.allowPartial) flags.allow_partial = 'true';
	const response = await fetchImpl(
		`/Api/core/Package/${encodeURIComponent(name)}/upgrade${packageActionQuery(
			opts?.signature,
			flags
		)}`,
		{
			method: 'POST',
			headers: {
				'Content-Type': 'application/octet-stream',
				'X-Requested-With': 'XMLHttpRequest'
			},
			body: archive
		}
	);
	if (!response.ok) throw await parseError(response);
	return normaliseEnqueue(await response.json());
}

/** Plans a registry-sourced upgrade: the JSON body names the release, the
 *  backend fetches the archive from the registry and answers the same
 *  upgrade plan the upload path returns. */
export async function planRegistryUpgrade(
	fetchImpl: FetchImpl,
	name: string,
	source: RegistrySource
): Promise<UpgradePlan> {
	const response = await fetchImpl(
		`/Api/core/Package/${encodeURIComponent(name)}/upgrade${packageActionQuery(undefined, {
			dry_run: 'true'
		})}`,
		{
			method: 'POST',
			headers: {
				'Content-Type': 'application/json',
				'X-Requested-With': 'XMLHttpRequest'
			},
			body: JSON.stringify(registryBody(source))
		}
	);
	if (!response.ok) throw await parseError(response);
	return normaliseUpgradePlan(await response.json());
}

/** Enqueues a registry-sourced upgrade. `allowPartial` keeps customized
 *  surfaces (status `partially_upgraded`); without it the route answers
 *  `409` on drift. */
export async function enqueueRegistryUpgrade(
	fetchImpl: FetchImpl,
	name: string,
	source: RegistrySource,
	opts?: { allowPartial?: boolean }
): Promise<EnqueueResult> {
	const flags: Record<string, string> = {};
	if (opts?.allowPartial) flags.allow_partial = 'true';
	const response = await fetchImpl(
		`/Api/core/Package/${encodeURIComponent(name)}/upgrade${packageActionQuery(undefined, flags)}`,
		{
			method: 'POST',
			headers: {
				'Content-Type': 'application/json',
				'X-Requested-With': 'XMLHttpRequest'
			},
			body: JSON.stringify(registryBody(source))
		}
	);
	if (!response.ok) throw await parseError(response);
	return normaliseEnqueue(await response.json());
}

function normaliseUpgradePlan(parsed: Record<string, unknown>): UpgradePlan {
	return {
		installed_version: String(parsed.installed_version ?? ''),
		target_version: String(parsed.target_version ?? ''),
		domains: asPairList(parsed.domains),
		doctypes: asStringList(parsed.doctypes),
		role_templates: asStringList(parsed.role_templates),
		apps: asAppList(parsed.apps),
		seed_documents: typeof parsed.seed_documents === 'number' ? parsed.seed_documents : 0,
		drift: asDriftList(parsed.drift),
		template_impact: asImpactList(parsed.template_impact),
		removed_doctypes: asStringList(parsed.removed_doctypes),
		seed_conflicts: asStringList(parsed.seed_conflicts)
	};
}

function asDriftList(value: unknown): UpgradeDrift[] {
	if (!Array.isArray(value)) return [];
	return value
		.filter(
			(entry): entry is { kind: string; id: string; state: string } =>
				!!entry &&
				typeof entry === 'object' &&
				typeof (entry as { kind?: unknown }).kind === 'string' &&
				typeof (entry as { id?: unknown }).id === 'string'
		)
		.map((entry) => ({
			kind: entry.kind,
			id: entry.id,
			state: typeof (entry as { state?: unknown }).state === 'string' ? entry.state : 'modified'
		}));
}

function asImpactList(value: unknown): UpgradeImpactEntry[] {
	if (!Array.isArray(value)) return [];
	return value
		.filter(
			(entry): entry is { template: string; roles: UpgradeImpactRole[] } =>
				!!entry &&
				typeof entry === 'object' &&
				typeof (entry as { template?: unknown }).template === 'string'
		)
		.map((entry) => ({
			template: entry.template,
			roles: Array.isArray(entry.roles)
				? entry.roles.filter(
						(role): role is UpgradeImpactRole =>
							!!role &&
							typeof role === 'object' &&
							typeof (role as { role?: unknown }).role === 'string'
					)
				: []
		}));
}

// ── Uninstall ──────────────────────────────────────────────────────────

/** Enqueues the uninstall job — the strongest package teardown. No body:
 *  the record itself names the domains, templates, and apps. */
export async function enqueuePackageUninstall(
	fetchImpl: FetchImpl,
	name: string
): Promise<EnqueueResult> {
	const response = await fetchImpl(`/Api/core/Package/${encodeURIComponent(name)}/uninstall`, {
		method: 'POST',
		headers: { 'X-Requested-With': 'XMLHttpRequest' }
	});
	if (!response.ok) throw await parseError(response);
	return normaliseEnqueue(await response.json());
}

// ── Catalog fetch ──────────────────────────────────────────────────────

/** Fetches the verified registry index, marked with the install state.
 *  A disabled registry answers `{enabled: false}` — the UI hides the
 *  catalog section. */
export async function fetchCatalog(fetchImpl: FetchImpl): Promise<CatalogResponse> {
	const response = await fetchImpl('/Api/core/Package/catalog');
	if (!response.ok) throw await parseError(response);
	const body = (await response.json()) as Record<string, unknown>;
	if (body?.enabled === false) return { enabled: false, fetchedAt: null, packages: [] };
	const rawPackages = Array.isArray(body?.packages) ? body.packages : [];
	return {
		enabled: true,
		fetchedAt: typeof body?.fetched_at === 'string' ? body.fetched_at : null,
		packages: rawPackages
			.filter((e): e is Record<string, unknown> => !!e)
			.map(normaliseCatalogEntry)
	};
}

function normaliseCatalogEntry(entry: Record<string, unknown>): CatalogEntry {
	const versions = asStringList(entry.versions);
	const releases = Array.isArray(entry.releases)
		? (
				entry.releases.filter(
					(r): r is Record<string, unknown> => !!r && typeof r === 'object'
				) as Record<string, unknown>[]
			).map((r) => ({
				version: String(r.version ?? ''),
				date: typeof r.date === 'string' ? r.date : '',
				notes: typeof r.notes === 'string' ? r.notes : ''
			}))
		: [];
	const content =
		entry.content && typeof entry.content === 'object'
			? (() => {
					const c = entry.content as Record<string, unknown>;
					if (
						typeof c.domains !== 'number' ||
						typeof c.role_templates !== 'number' ||
						typeof c.apps !== 'number'
					)
						return null;
					return { domains: c.domains, role_templates: c.role_templates, apps: c.apps };
				})()
			: null;
	return {
		name: String(entry.name ?? ''),
		title: String(entry.title ?? entry.name ?? ''),
		summary: String(entry.summary ?? ''),
		publisher: String(entry.publisher ?? ''),
		readme_url: String(entry.readme_url ?? ''),
		versions,
		releases,
		tags: asStringList(entry.tags),
		license: typeof entry.license === 'string' ? entry.license : '',
		repository: typeof entry.repository === 'string' ? entry.repository : '',
		verified: typeof entry.verified === 'boolean' ? entry.verified : null,
		site: typeof entry.site === 'string' ? entry.site : '',
		content,
		installed_version: typeof entry.installed_version === 'string' ? entry.installed_version : null,
		installed_status: typeof entry.installed_status === 'string' ? entry.installed_status : null
	};
}

/** Fetches one package's README through the backend's server-side proxy —
 *  the browser never talks to the registry. Rejects with the backend's
 *  message (404 when the package is unknown or carries no readme). */
export async function fetchReadme(fetchImpl: FetchImpl, name: string): Promise<string> {
	const response = await fetchImpl(`/Api/core/Package/catalog/${encodeURIComponent(name)}/readme`);
	if (!response.ok) throw await parseError(response);
	return await response.text();
}

/** Strict semver comparison: true when `a` is newer than `b` — the
 *  Updates tab and the version card's move-forward rule. */
export function versionNewerThan(a: string, b: string): boolean {
	return compareVersions(a, b) > 0;
}

/** The catalog's latest version: strict semver ordering — numeric
 *  release parts compared numerically, a pre-release suffix sorted below
 *  the release. The registry index is first-party and curated, so a
 *  malformed version simply loses the comparison. */
export function latestVersion(versions: string[]): string | null {
	let best: string | null = null;
	for (const version of versions) {
		if (best === null || compareVersions(version, best) > 0) best = version;
	}
	return best;
}

function compareVersions(a: string, b: string): number {
	const va = parseVersion(a);
	const vb = parseVersion(b);
	for (let i = 0; i < va.nums.length; i++) {
		if (va.nums[i] !== vb.nums[i]) return va.nums[i] - vb.nums[i];
	}
	// Equal release parts: a pre-release sorts below the release; two
	// pre-releases compare lexically.
	if (va.pre === vb.pre) return 0;
	if (va.pre === null) return 1;
	if (vb.pre === null) return -1;
	return va.pre < vb.pre ? -1 : va.pre > vb.pre ? 1 : 0;
}

function parseVersion(version: string): { nums: number[]; pre: string | null } {
	const match = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.]+))?\b/.exec(version.trim());
	if (!match) {
		// Unparseable: sorts below every well-formed release, lexically among itself.
		return { nums: [0, 0, 0], pre: version };
	}
	return {
		nums: [Number(match[1]), Number(match[2]), Number(match[3])],
		pre: match[4] ?? null
	};
}

// ── Status + wait ──────────────────────────────────────────────────────

export async function fetchPackageJobStatus(
	fetchImpl: FetchImpl,
	jobId: string
): Promise<PackageJobStatus> {
	const response = await fetchImpl(`/Api/core/Package/install/${jobId}`);
	if (!response.ok) throw await parseError(response);
	const body = await response.json();
	return {
		id: body.id,
		status: body.status,
		result: body.result ?? null,
		error: body.error ?? null,
		details: Array.isArray(body.details) ? body.details : null
	};
}

const TERMINAL = new Set(['succeeded', 'failed']);

/**
 * Polls the status route until the job is terminal or the deadline passes.
 * Resolution timing is injectable through `opts.delay` (defaults to a real
 * `setTimeout`) so tests drive the clock synchronously.
 */
export async function pollPackageJob(
	fetchImpl: FetchImpl,
	jobId: string,
	opts?: { pollMs?: number; timeoutMs?: number; delay?: (ms: number) => Promise<void> }
): Promise<PollOutcome> {
	const pollMs = opts?.pollMs ?? 500;
	const timeoutMs = opts?.timeoutMs ?? 120_000;
	const delay = opts?.delay ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
	const deadline = Date.now() + timeoutMs;

	while (true) {
		const status = await fetchPackageJobStatus(fetchImpl, jobId);
		if (TERMINAL.has(status.status)) return { mode: 'resolved', status };
		if (Date.now() >= deadline) return { mode: 'timeout' };
		await delay(pollMs);
	}
}

// ── Terminal-result normalisers ────────────────────────────────────────

/** The terminal-status shape the dialog branches on. */
export function installReportOf(
	result: Record<string, unknown> | null | undefined
): PackageInstallReport | null {
	if (
		result &&
		typeof result === 'object' &&
		typeof (result as unknown as PackageInstallReport).role_templates_created === 'number'
	) {
		return result as unknown as PackageInstallReport;
	}
	return null;
}

/** The upgrade job's result, keyed on `status` + `skipped_surfaces` — the
 *  fields only an upgrade report carries. */
export function upgradeReportOf(
	result: Record<string, unknown> | null | undefined
): UpgradeReport | null {
	if (
		result &&
		typeof result === 'object' &&
		typeof (result as { status?: unknown }).status === 'string' &&
		typeof (result as { skipped_surfaces?: unknown }).skipped_surfaces !== 'undefined'
	) {
		return result as unknown as UpgradeReport;
	}
	return null;
}

/** The uninstall job's result, keyed on `domains_dropped`. */
export function uninstallReportOf(
	result: Record<string, unknown> | null | undefined
): UninstallReport | null {
	if (
		result &&
		typeof result === 'object' &&
		typeof (result as { domains_dropped?: unknown }).domains_dropped === 'number'
	) {
		return result as unknown as UninstallReport;
	}
	return null;
}

// ── File helpers (client-side guards only — never authoritative) ──────

/** Detects the package archive extensions the install route accepts. The
 * backend sniffs the zip magic bytes; this check only guards the obvious
 * wrong file before an upload leaves the browser. */
export function isPackageFile(file: File): boolean {
	const name = file.name.toLowerCase();
	return name.endsWith('.facet-pkg') || name.endsWith('.zip');
}

/** Reads the publisher's detached signature file — the base64 Ed25519
 *  signature the upload routes carry in the `signature` query parameter.
 *  Trims the trailing newline text editors add. */
export async function readSignatureFile(file: File): Promise<string> {
	return (await file.text()).trim();
}
