// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it, vi } from 'vitest';
import {
	PackageClientError,
	enqueuePackageInstall,
	enqueuePackageUninstall,
	enqueuePackageUpgrade,
	enqueueRegistryInstall,
	enqueueRegistryUpgrade,
	fetchCatalog,
	fetchPackageJobStatus,
	fetchReadme,
	installReportOf,
	isPackageFile,
	latestVersion,
	packageOptionsQuery,
	planPackage,
	planPackageUpgrade,
	planRegistryPackage,
	planRegistryUpgrade,
	pollPackageJob,
	readSignatureFile,
	uninstallReportOf,
	upgradeReportOf,
	versionNewerThan
} from './packagesClient.js';

function jsonResponse(body: unknown, status = 200): Response {
	return new Response(JSON.stringify(body), {
		status,
		headers: { 'Content-Type': 'application/json' }
	});
}

function makeFetch(handler: (url: string, init?: RequestInit) => Response | Promise<Response>) {
	return vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
		const url = typeof input === 'string' ? input : input.toString();
		return handler(url, init);
	});
}

function packageFile(name = 'crm-b2b-1.2.0.facet-pkg'): File {
	return new File(['PK\x03\x04 package'], name, { type: 'application/zip' });
}

const PLAN_BODY = {
	manifest: { name: 'crm-b2b', version: '1.2.0', title: 'CRM for B2B', publisher: 'amplitude' },
	domains: [{ provided: 'crm', target: 'crm' }],
	doctypes: ['crm.Widget'],
	role_templates: ['crm_sales'],
	offered_roles: ['sales'],
	apps: [
		{ slug: 'portal', rights: 3 },
		{ slug: 'widgetkit', rights: 0 }
	],
	seed_documents: 3
};

describe('packageOptionsQuery', () => {
	it('encodes into pairs and roles in the CLI grammar', () => {
		const qs = packageOptionsQuery({ into: { crm: 'crm2', hr: 'hr2' }, roles: ['sales', 'ops'] });
		// `=` and `,` encode inside the value; the backend partitions each pair.
		expect(qs.startsWith('?into=')).toBe(true);
		expect(qs).toContain('crm%3Dcrm2');
		expect(qs).toContain('hr%3Dhr2');
		expect(qs.endsWith('roles=sales%2Cops')).toBe(true);
	});
	it('skips empty options', () => {
		expect(packageOptionsQuery()).toBe('');
		expect(packageOptionsQuery({})).toBe('');
		expect(packageOptionsQuery({ into: {}, roles: [] })).toBe('');
	});
	it('drops blank rename targets', () => {
		expect(packageOptionsQuery({ into: { crm: '  ' } })).toBe('');
	});
	it('appends the trimmed signature parameter', () => {
		const qs = packageOptionsQuery({ roles: ['sales'] }, '  abc+1/2==\n');
		expect(qs).toBe('?roles=sales&signature=abc%2B1%2F2%3D%3D');
		expect(packageOptionsQuery(undefined, '   ')).toBe('');
	});
});

describe('planPackage', () => {
	it('POSTs the archive with the options query and parses the plan', async () => {
		const file = packageFile();
		const fetchImpl = makeFetch((url, init) => {
			expect(url.startsWith('/Api/core/Package/plan?into=crm%3Dcrm2&roles=sales')).toBe(true);
			expect(init?.method).toBe('POST');
			expect((init?.headers as Record<string, string>)['X-Requested-With']).toBe('XMLHttpRequest');
			expect((init?.headers as Record<string, string>)['Content-Type']).toBe(
				'application/octet-stream'
			);
			expect(init?.body).toBe(file);
			return jsonResponse(PLAN_BODY, 200);
		});

		const plan = await planPackage(fetchImpl, file, { into: { crm: 'crm2' }, roles: ['sales'] });
		expect(plan.manifest.name).toBe('crm-b2b');
		expect(plan.domains[0].target).toBe('crm');
		expect(plan.offered_roles).toEqual(['sales']);
		expect(plan.seed_documents).toBe(3);
	});

	it('surfaces the backend refusal message', async () => {
		const fetchImpl = makeFetch(() => jsonResponse({ error: "Domain 'crm2' already exists" }, 409));
		await expect(planPackage(fetchImpl, packageFile(), { into: { crm: 'crm2' } })).rejects.toThrow(
			"Domain 'crm2' already exists"
		);
		await expect(
			planPackage(fetchImpl, packageFile(), { into: { crm: 'crm2' } })
		).rejects.toBeInstanceOf(PackageClientError);
	});
});

describe('enqueuePackageInstall', () => {
	it('POSTs the archive and parses the enqueue body', async () => {
		const file = packageFile();
		const fetchImpl = makeFetch((url, init) => {
			expect(url.startsWith('/Api/core/Package/install?roles=sales')).toBe(true);
			expect(init?.body).toBe(file);
			return jsonResponse(
				{
					job_id: 'j1',
					package: 'crm-b2b',
					version: '1.2.0',
					status_url: '/Api/core/Package/install/j1'
				},
				202
			);
		});

		const result = await enqueuePackageInstall(fetchImpl, file, { roles: ['sales'] });
		expect(result.jobId).toBe('j1');
		expect(result.package).toBe('crm-b2b');
		expect(result.version).toBe('1.2.0');
	});
});

describe('pollPackageJob', () => {
	it('resolves when the job reaches a terminal status', async () => {
		const responses = ['pending', 'running', 'failed'];
		let call = 0;
		const fetchImpl = makeFetch((url) => {
			expect(url).toBe('/Api/core/Package/install/j9');
			const status = responses[Math.min(call++, responses.length - 1)];
			return jsonResponse({ id: 'j9', status, error: 'boom', result: null, details: [] }, 200);
		});

		const outcome = await pollPackageJob(fetchImpl, 'j9', { pollMs: 1, delay: async () => {} });
		expect(outcome.mode).toBe('resolved');
		if (outcome.mode === 'resolved') {
			expect(outcome.status.status).toBe('failed');
			expect(outcome.status.error).toBe('boom');
		}
	});

	it('times out past the deadline', async () => {
		const fetchImpl = makeFetch(() => jsonResponse({ id: 'j1', status: 'running' }, 200));
		const outcome = await pollPackageJob(fetchImpl, 'j1', {
			pollMs: 1,
			timeoutMs: 5,
			delay: async () => {}
		});
		expect(outcome.mode).toBe('timeout');
	});

	it('fetchPackageJobStatus normalises the body', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse({ id: 'j2', status: 'succeeded', result: { name: 'x' } }, 200)
		);
		const status = await fetchPackageJobStatus(fetchImpl, 'j2');
		expect(status.details).toBeNull();
		expect(status.result).toEqual({ name: 'x' });
	});
});

describe('registry install source', () => {
	it('planRegistryPackage POSTs the JSON body and parses the plan', async () => {
		const fetchImpl = makeFetch((url, init) => {
			expect(url).toBe('/Api/core/Package/plan');
			expect(init?.method).toBe('POST');
			expect((init?.headers as Record<string, string>)['Content-Type']).toBe('application/json');
			expect(JSON.parse(String(init?.body))).toEqual({
				name: 'crm-b2b',
				version: '1.2.0',
				into: { crm: 'crm2' },
				roles: ['sales']
			});
			return jsonResponse(PLAN_BODY, 200);
		});

		const plan = await planRegistryPackage(
			fetchImpl,
			{ name: 'crm-b2b', version: '1.2.0' },
			{ into: { crm: 'crm2' }, roles: ['sales'] }
		);
		expect(plan.manifest.name).toBe('crm-b2b');
		expect(plan.doctypes).toEqual(['crm.Widget']);
	});

	it('enqueueRegistryInstall parses the enqueue body', async () => {
		const fetchImpl = makeFetch((url, init) => {
			expect(url).toBe('/Api/core/Package/install');
			expect(JSON.parse(String(init?.body))).toEqual({ name: 'crm-b2b', version: '1.2.0' });
			return jsonResponse(
				{ job_id: 'j7', status_url: '/s7', package: 'crm-b2b', version: '1.2.0' },
				202
			);
		});
		const result = await enqueueRegistryInstall(fetchImpl, { name: 'crm-b2b', version: '1.2.0' });
		expect(result.jobId).toBe('j7');
		expect(result.version).toBe('1.2.0');
	});

	it('surfaces the backend refusal message', async () => {
		const fetchImpl = makeFetch(() => jsonResponse({ error: 'not in the registry index' }, 404));
		await expect(
			planRegistryPackage(fetchImpl, { name: 'nope', version: '1.0.0' })
		).rejects.toThrow('not in the registry index');
	});
});

describe('planPackageUpgrade', () => {
	const UPGRADE_PLAN = {
		installed_version: '1.2.0',
		target_version: '2.0.0',
		domains: [{ provided: 'crm', target: 'crm' }],
		doctypes: ['crm.Company', 'crm.Deal'],
		role_templates: ['crm_sales'],
		apps: [{ slug: 'deals', rights: 2 }],
		seed_documents: 5,
		drift: [{ kind: 'document_view', id: 'crm.Deal.pipeline', state: 'modified' }],
		template_impact: [
			{
				template: 'crm_sales',
				roles: [
					{
						role: 'iam.Roles.sales',
						members: 4,
						lines_added: [],
						lines_removed: [],
						tags_added: [],
						tags_removed: [],
						widens: true
					}
				]
			}
		],
		removed_doctypes: ['crm.LegacyLead']
	};

	it('POSTs the archive with dry_run=true and the signature', async () => {
		const file = packageFile();
		const fetchImpl = makeFetch((url, init) => {
			expect(url).toBe('/Api/core/Package/crm-b2b/upgrade?dry_run=true&signature=sig%2B9');
			expect(init?.method).toBe('POST');
			expect(init?.body).toBe(file);
			return jsonResponse(UPGRADE_PLAN, 200);
		});

		const plan = await planPackageUpgrade(fetchImpl, 'crm-b2b', file, 'sig+9');
		expect(plan.installed_version).toBe('1.2.0');
		expect(plan.target_version).toBe('2.0.0');
		expect(plan.drift[0].id).toBe('crm.Deal.pipeline');
		expect(plan.template_impact[0].roles[0].widens).toBe(true);
		expect(plan.removed_doctypes).toEqual(['crm.LegacyLead']);
	});

	it('surfaces the backend refusal message', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse({ error: 'already the installed version' }, 422)
		);
		await expect(planPackageUpgrade(fetchImpl, 'crm-b2b', packageFile())).rejects.toThrow(
			'already the installed version'
		);
	});
});

describe('enqueuePackageUpgrade', () => {
	it('carries allow_partial only when asked', async () => {
		const fetchImpl = makeFetch((url) => {
			expect(url).toBe('/Api/core/Package/crm-b2b/upgrade?allow_partial=true&signature=s');
			return jsonResponse(
				{ job_id: 'j8', package: 'crm-b2b', version: '2.0.0', status_url: '/s8' },
				202
			);
		});
		const result = await enqueuePackageUpgrade(fetchImpl, 'crm-b2b', packageFile(), {
			signature: 's',
			allowPartial: true
		});
		expect(result.version).toBe('2.0.0');
	});

	it('omits the flags on a plain upgrade', async () => {
		const fetchImpl = makeFetch((url) => {
			expect(url).toBe('/Api/core/Package/crm-b2b/upgrade');
			return jsonResponse(
				{ job_id: 'j8', package: 'crm-b2b', version: '2.0.0', status_url: '/s8' },
				202
			);
		});
		await enqueuePackageUpgrade(fetchImpl, 'crm-b2b', packageFile());
	});
});

describe('enqueuePackageUninstall', () => {
	it('POSTs without a body and normalises the absent version', async () => {
		const fetchImpl = makeFetch((url, init) => {
			expect(url).toBe('/Api/core/Package/crm-b2b/uninstall');
			expect(init?.method).toBe('POST');
			expect(init?.body).toBeUndefined();
			return jsonResponse({ job_id: 'j9', package: 'crm-b2b', status_url: '/s9' }, 202);
		});
		const result = await enqueuePackageUninstall(fetchImpl, 'crm-b2b');
		expect(result.jobId).toBe('j9');
		expect(result.version).toBe('');
	});
});

describe('fetchCatalog', () => {
	it('normalises the enabled answer', async () => {
		const fetchImpl = makeFetch((url) => {
			expect(url).toBe('/Api/core/Package/catalog');
			return jsonResponse(
				{
					enabled: true,
					fetched_at: '2026-12-08T10:00:00Z',
					packages: [
						{
							name: 'crm-b2b',
							title: 'CRM for B2B',
							summary: 'Companies, contacts, deals.',
							publisher: 'amplitude',
							readme_url: 'https://example.com/readme',
							versions: ['1.2.0', '1.3.0'],
							installed_version: '1.2.0',
							installed_status: 'installed'
						}
					]
				},
				200
			);
		});
		const catalog = await fetchCatalog(fetchImpl);
		expect(catalog.enabled).toBe(true);
		expect(catalog.fetchedAt).toBe('2026-12-08T10:00:00Z');
		expect(catalog.packages[0].versions).toEqual(['1.2.0', '1.3.0']);
		expect(catalog.packages[0].installed_version).toBe('1.2.0');
	});

	it('answers a disabled registry with an empty package list', async () => {
		const fetchImpl = makeFetch(() => jsonResponse({ enabled: false }, 200));
		const catalog = await fetchCatalog(fetchImpl);
		expect(catalog.enabled).toBe(false);
		expect(catalog.packages).toEqual([]);
	});

	it('surfaces registry failures', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse({ error: 'The registry index signature did not verify' }, 502)
		);
		await expect(fetchCatalog(fetchImpl)).rejects.toThrow('did not verify');
	});
});

describe('registry upgrade', () => {
	const UPGRADE_PLAN = {
		installed_version: '1.2.0',
		target_version: '2.0.0',
		domains: [{ provided: 'crm', target: 'crm' }],
		doctypes: ['crm.Company'],
		role_templates: ['crm_sales'],
		apps: [],
		seed_documents: 0,
		drift: [],
		template_impact: [],
		removed_doctypes: []
	};

	it('planRegistryUpgrade POSTs the JSON body with dry_run=true', async () => {
		const fetchImpl = makeFetch((url, init) => {
			expect(url).toBe('/Api/core/Package/crm-b2b/upgrade?dry_run=true');
			expect(init?.method).toBe('POST');
			expect((init?.headers as Record<string, string>)['Content-Type']).toBe('application/json');
			expect(JSON.parse(String(init?.body))).toEqual({ name: 'crm-b2b', version: '2.0.0' });
			return jsonResponse(UPGRADE_PLAN, 200);
		});

		const plan = await planRegistryUpgrade(fetchImpl, 'crm-b2b', {
			name: 'crm-b2b',
			version: '2.0.0'
		});
		expect(plan.installed_version).toBe('1.2.0');
		expect(plan.target_version).toBe('2.0.0');
	});

	it('enqueueRegistryUpgrade carries allow_partial only when asked', async () => {
		const fetchImpl = makeFetch((url) => {
			expect(url).toBe('/Api/core/Package/crm-b2b/upgrade?allow_partial=true');
			return jsonResponse(
				{ job_id: 'j5', package: 'crm-b2b', version: '2.0.0', status_url: '/s5' },
				202
			);
		});
		const result = await enqueueRegistryUpgrade(
			fetchImpl,
			'crm-b2b',
			{ name: 'crm-b2b', version: '2.0.0' },
			{ allowPartial: true }
		);
		expect(result.version).toBe('2.0.0');
	});

	it('surfaces the backend refusal message', async () => {
		const fetchImpl = makeFetch(() => jsonResponse({ error: 'no such release' }, 404));
		await expect(
			planRegistryUpgrade(fetchImpl, 'crm-b2b', { name: 'crm-b2b', version: '9.9.9' })
		).rejects.toThrow('no such release');
	});
});

describe('fetchReadme', () => {
	it('returns the raw markdown text from the proxy route', async () => {
		const fetchImpl = makeFetch((url) => {
			expect(url).toBe('/Api/core/Package/catalog/hr-core/readme');
			return new Response('# HR Core\nHello', {
				status: 200,
				headers: { 'Content-Type': 'text/markdown' }
			});
		});
		await expect(fetchReadme(fetchImpl, 'hr-core')).resolves.toBe('# HR Core\nHello');
	});

	it('surfaces the backend refusal (unknown package, no readme)', async () => {
		const fetchImpl = makeFetch(() => jsonResponse({ error: 'no readme' }, 404));
		await expect(fetchReadme(fetchImpl, 'hr-core')).rejects.toThrow('no readme');
	});
});

describe('latestVersion', () => {
	it('picks the highest semver, pre-release below release', () => {
		expect(latestVersion(['1.2.0', '1.10.0', '1.9.0'])).toBe('1.10.0');
		expect(latestVersion(['2.0.0-beta.1', '1.9.9'])).toBe('2.0.0-beta.1');
		expect(latestVersion(['2.0.0-beta.1', '2.0.0'])).toBe('2.0.0');
		expect(latestVersion([])).toBeNull();
	});
});

describe('catalog metadata normalisation', () => {
	it('keeps the enriched fields and defaults the absent ones', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse(
				{
					enabled: true,
					packages: [
						{
							name: 'hr-core',
							title: 'HR Core',
							summary: 'People, positions, contracts.',
							publisher: 'amplitude',
							readme_url: 'https://reg/readme',
							versions: ['0.8.0', '0.9.0'],
							releases: [
								{ version: '0.9.0', date: '2026-12-02', notes: 'Contract reminders.' },
								{ version: '0.8.0' }
							],
							tags: ['hr', 'people'],
							license: 'Apache-2.0',
							repository: 'https://github.com/x/pkg-hr',
							verified: true,
							site: 'amplitude.solutions',
							content: { domains: 1, role_templates: 4, apps: 2 },
							installed_version: '0.8.0',
							installed_status: 'installed'
						}
					]
				},
				200
			)
		);
		const catalog = await fetchCatalog(fetchImpl);
		const entry = catalog.packages[0];
		expect(entry.tags).toEqual(['hr', 'people']);
		expect(entry.license).toBe('Apache-2.0');
		expect(entry.repository).toBe('https://github.com/x/pkg-hr');
		expect(entry.verified).toBe(true);
		expect(entry.site).toBe('amplitude.solutions');
		expect(entry.content).toEqual({ domains: 1, role_templates: 4, apps: 2 });
		expect(entry.releases).toEqual([
			{ version: '0.9.0', date: '2026-12-02', notes: 'Contract reminders.' },
			{ version: '0.8.0', date: '', notes: '' }
		]);
	});

	it('normalises a bare index entry — verified null, content null, lists empty', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse({ enabled: true, packages: [{ name: 'x', versions: ['1.0.0'] }] }, 200)
		);
		const catalog = await fetchCatalog(fetchImpl);
		const entry = catalog.packages[0];
		expect(entry.verified).toBeNull();
		expect(entry.content).toBeNull();
		expect(entry.releases).toEqual([]);
		expect(entry.tags).toEqual([]);
		expect(entry.license).toBe('');
		expect(entry.repository).toBe('');
		expect(entry.site).toBe('');
		expect(entry.installed_version).toBeNull();
		expect(entry.installed_status).toBeNull();
	});

	it('keeps verified false (the community marker)', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse({ enabled: true, packages: [{ name: 'x', verified: false }] }, 200)
		);
		const catalog = await fetchCatalog(fetchImpl);
		expect(catalog.packages[0].verified).toBe(false);
	});

	it('drops a malformed content object', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse({ enabled: true, packages: [{ name: 'x', content: { domains: 'many' } }] }, 200)
		);
		const catalog = await fetchCatalog(fetchImpl);
		expect(catalog.packages[0].content).toBeNull();
	});
});

describe('plan facet requirements', () => {
	it('reads facet, facet_version and requires_domains, defaulting to empty', async () => {
		const fetchImpl = makeFetch(() =>
			jsonResponse(
				{
					...PLAN_BODY,
					facet: '>= 0.2.6',
					facet_version: '0.2.7',
					requires_domains: ['directory']
				},
				200
			)
		);
		const plan = await planRegistryPackage(fetchImpl, { name: 'hr-core', version: '0.9.0' });
		expect(plan.facet).toBe('>= 0.2.6');
		expect(plan.facet_version).toBe('0.2.7');
		expect(plan.requires_domains).toEqual(['directory']);

		const bare = await planRegistryPackage(
			makeFetch(() => jsonResponse(PLAN_BODY, 200)),
			{ name: 'x', version: '1.0.0' }
		);
		expect(bare.facet).toBe('');
		expect(bare.facet_version).toBe('');
		expect(bare.requires_domains).toEqual([]);
	});

	it('parses app rights counts and accepts the legacy slug-only shape', async () => {
		const fetchImpl = makeFetch(() => jsonResponse(PLAN_BODY, 200));
		const plan = await planRegistryPackage(fetchImpl, { name: 'x', version: '1.0.0' });
		expect(plan.apps).toEqual([
			{ slug: 'portal', rights: 3 },
			{ slug: 'widgetkit', rights: 0 }
		]);

		const legacy = await planRegistryPackage(
			makeFetch(() => jsonResponse({ ...PLAN_BODY, apps: ['portal', 42] }, 200)),
			{ name: 'x', version: '1.0.0' }
		);
		expect(legacy.apps).toEqual([{ slug: 'portal', rights: null }]);
	});
});

describe('versionNewerThan', () => {
	it('compares semver strictly, pre-release below release', () => {
		expect(versionNewerThan('2.0.0', '1.9.9')).toBe(true);
		expect(versionNewerThan('1.2.0', '1.2.0')).toBe(false);
		expect(versionNewerThan('1.2.0-beta.1', '1.2.0')).toBe(false);
		expect(versionNewerThan('1.10.0', '1.9.0')).toBe(true);
	});
});

describe('readSignatureFile', () => {
	it('trims the trailing newline', async () => {
		const sig = new File(['abc+1/2==\n'], 'pkg.sig', { type: 'text/plain' });
		await expect(readSignatureFile(sig)).resolves.toBe('abc+1/2==');
	});
});

describe('report normalisers', () => {
	it('installReportOf accepts a counters report and rejects anything else', () => {
		const report = installReportOf({ name: 'x', role_templates_created: 2 });
		expect(report?.role_templates_created).toBe(2);
		expect(installReportOf(null)).toBeNull();
		expect(installReportOf({ other: 1 })).toBeNull();
	});

	it('upgradeReportOf keys on status + skipped_surfaces', () => {
		const report = upgradeReportOf({
			name: 'x',
			status: 'partially_upgraded',
			skipped_surfaces: ['a']
		});
		expect(report?.status).toBe('partially_upgraded');
		expect(upgradeReportOf({ name: 'x', status: 'installed' })).toBeNull();
		expect(upgradeReportOf(null)).toBeNull();
	});

	it('uninstallReportOf keys on domains_dropped', () => {
		const report = uninstallReportOf({ name: 'x', domains_dropped: 2, warnings: [] });
		expect(report?.domains_dropped).toBe(2);
		expect(uninstallReportOf({ name: 'x' })).toBeNull();
		expect(uninstallReportOf(undefined)).toBeNull();
	});
});

describe('isPackageFile', () => {
	it('guards by extension', () => {
		expect(isPackageFile(packageFile())).toBe(true);
		expect(isPackageFile(packageFile('p.zip'))).toBe(true);
		expect(isPackageFile(packageFile('p.tar.gz'))).toBe(false);
		expect(isPackageFile(packageFile('p.txt'))).toBe(false);
	});
});
