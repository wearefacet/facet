// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import {
	test,
	expect,
	type APIRequestContext,
	type BrowserContext,
	type Locator,
	type Page
} from '@playwright/test';

/**
 * Role templates: a composed role follows `iam.RoleTemplate` documents and
 * re-merges when they change (`doc/backend/rbac.md` → Role templates and
 * composition).
 *
 * The scenario owns one template (`ledger_reader`) and one composed role
 * (`vault_operator`) over a `vault.Ledger` doctype whose `secret_note`
 * field is tagged `confidential`, then pins the feature end to end:
 *
 * 1. authoring — the templates page creates the template and the grants
 *    matrix writes its rights (admin, through the UI);
 * 2. composition — the new-role dialog's "Templates" start composes
 *    `vault_operator` (server-side merge; the editor renders the
 *    ◆ Composed badge, the Built-from strip and the merged, read-only
 *    matrix);
 * 3. enforcement — the operator's masked GET omits the invisible field
 *    and the create is refused while the template only grants `read`;
 * 4. propagation — widening the template runs the impact preview (1
 *    composed role, 1 member) and, once confirmed, the referencing role
 *    re-merges; the operator's live session gains the `create` right
 *    without a re-login (fan-out);
 * 5. authority boundaries — `409 template_in_use` on a referenced
 *    delete, `422 ambiguous_composition` (refs + rights in one write),
 *    `422 unknown_template` (unknown ref);
 * 6. detach — the editor's Detach flow turns the role custom: rights
 *    stay materialized, `derived_from` records the provenance, and the
 *    template becomes deletable.
 *
 * Arrange runs over the admin API (`harness §4`); the browser drives the
 * configure surfaces under test. The non-admin actor authenticates
 * through the real login flow; its assertions ride the context-bound
 * `request`.
 */

// ── Constants ──────────────────────────────────────────────────────────────

/** The domain and doctype the scenario owns (fresh per stack). */
const DOMAIN = 'vault';
const DOCTYPE = 'Ledger';

/** The hidden field's tag and the value that must never leak. */
const HIDDEN_TAG = 'confidential';
const HIDDEN_FIELD = 'secret_note';
const HIDDEN_VALUE = 'payroll-topup-9137';

/** The visible field the caller may write and read. */
const VISIBLE_FIELD = 'name';
const VISIBLE_VALUE_INITIAL = 'Ledger row one';

/** The template and the composed role the scenario authors. */
const TEMPLATE_NAME = 'ledger_reader';
const TEMPLATE_LABEL = 'Ledger reader';
const TEMPLATE_REF = `iam.RoleTemplate.${TEMPLATE_NAME}`;
const ROLE_NAME = 'vault_operator';
const ROLE_REF = `iam.Roles.${ROLE_NAME}`;

/** The non-admin actor holding the composed role. */
const OPERATOR_EMAIL = 'vault.operator@example.tld';
const OPERATOR_NAME = 'Oscar Operator';
const OPERATOR_PASSWORD = 'Template-E2E-52';

/** The CSRF surface for scripted JSON writes (`HTTP::Helpers.require_csrf`). */
const CSRF_HEADERS = { 'X-Requested-With': 'XMLHttpRequest' as const };

// ── Helpers ────────────────────────────────────────────────────────────────

/** Logs each phase before running it: the list reporter stays silent until a
 * test finishes, so a long phase must say its name or a slow run is
 * indistinguishable from a hang. */
async function phase(name: string, body: () => Promise<void>): Promise<void> {
	console.log(`\n[${new Date().toISOString().slice(11, 19)}] >> ${name}`);
	await test.step(name, body);
}

/** GETs JSON and asserts the round trip succeeded. */
async function getJson(
	request: APIRequestContext,
	path: string,
	message: string
): Promise<{ data: Record<string, unknown>; meta?: Record<string, unknown> }> {
	const response = await request.get(path);
	const body = await response.text();
	expect(
		response.ok(),
		`${message} must succeed (HTTP ${response.status()}): ${body.slice(0, 400)}`
	).toBe(true);
	return JSON.parse(body);
}

/** POSTs JSON and asserts the write landed (CSRF-checked route). */
async function postJson(
	request: APIRequestContext,
	path: string,
	data: Record<string, unknown>,
	message: string
): Promise<{ data: Record<string, unknown>; meta: Record<string, unknown> }> {
	const response = await request.post(path, { headers: CSRF_HEADERS, data });
	const body = await response.text();
	expect(
		response.ok(),
		`${message} must succeed (HTTP ${response.status()}): ${body.slice(0, 400)}`
	).toBe(true);
	return JSON.parse(body);
}

/**
 * Creates an `iam.Account` and assigns it one role — the
 * `rbac-scoped-grants` pattern: create (starts `pending`), PATCH the role
 * refs, mint the one-time temporary password through the operator route.
 */
async function createAccountWithRole(
	request: APIRequestContext,
	email: string,
	displayName: string,
	roleRef: string
): Promise<{ id: string; tempPassword: string }> {
	const created = await postJson(
		request,
		'/Api/iam/Account',
		// The account doctype's human-label field is `name` (titled "Display
		// Name" in the UI); the old `display_name` key no longer exists.
		{ email, name: displayName },
		`creating the ${email} account`
	);
	const id = String(created.meta.id);
	expect(id, 'the account create returns a document id').toBeTruthy();

	const patched = await request.patch(`/Api/iam/Account/${id}`, {
		headers: CSRF_HEADERS,
		data: { roles: [roleRef], default_role: roleRef }
	});
	const patchBody = await patched.text();
	expect(
		patched.ok(),
		`assigning ${roleRef} to ${email} must succeed (HTTP ${patched.status()}): ${patchBody.slice(0, 400)}`
	).toBe(true);

	const tempResponse = await request.post(`/Api/iam/accounts/${id}/temporary-password`, {
		headers: CSRF_HEADERS,
		data: {}
	});
	const tempBody = await tempResponse.text();
	expect(
		tempResponse.ok(),
		`minting the temporary password for ${email} must succeed (HTTP ${tempResponse.status()}): ${tempBody.slice(0, 300)}`
	).toBe(true);
	const tempPassword = (JSON.parse(tempBody) as { temporary_password?: unknown }).temporary_password;
	expect(
		typeof tempPassword === 'string' && tempPassword.length > 8,
		'the temporary password is revealed once in the response'
	).toBe(true);
	return { id, tempPassword: String(tempPassword) };
}

/**
 * Mints a browser session through the real login flow (temporary password →
 * forced change → active). Returns when the context holds the session
 * cookies; the assertions afterwards ride the context-bound `request`.
 */
async function loginThroughUi(page: Page, email: string, tempPassword: string): Promise<void> {
	await page.goto('/Login');
	// The login form hydrates after SSR — submit before hydration reloads
	// /Login with the credentials in the URL (see rbac-scoped-grants).
	await page.waitForLoadState('networkidle', { timeout: 15_000 });
	await page.getByLabel('Email').fill(email);
	await page.getByLabel('Password').fill(tempPassword);
	await page.getByRole('button', { name: 'Sign in' }).click();

	await expect(page.getByRole('heading', { name: 'Set a new password' })).toBeVisible();
	await page.getByLabel('Current password').fill(tempPassword);
	await page.locator('input[id="input-New password"]').fill(OPERATOR_PASSWORD);
	await page.getByLabel('Confirm new password').fill(OPERATOR_PASSWORD);
	await page.getByRole('button', { name: 'Save password and continue' }).click();

	await expect(page).not.toHaveURL(/\/Login/);
}

/**
 * Narrows the grants matrix to the `Ledger` doctype: fills the tree filter,
 * expands what survives it, and returns the doctype's row. Every matrix
 * surface in this scenario (template editor, role editor) shows exactly one
 * matching row after the filter, so the row and its action cells stay
 * unambiguous.
 */
async function openLedgerMatrixRow(page: Page): Promise<Locator> {
	await page.getByLabel('Filter doctypes').fill(DOCTYPE);
	await page.getByRole('button', { name: 'Expand all' }).click();
	// The `.node-name` span holds a single expression, so its textContent is
	// exactly the doctype name and an anchored regex is safe here.
	const row = page
		.locator('.node-row')
		.filter({ has: page.locator('.node-name', { hasText: new RegExp(`^${DOCTYPE}$`) }) });
	await expect(row).toBeVisible();
	return row;
}

/**
 * Sets one action cell on a doctype row to unrestricted ("All") through the
 * bits-ui multi-select, then proves the cell took the value. The cell is
 * found through its bare action label — a string `hasText` (normalized
 * substring), because the label's raw textContent carries template
 * whitespace a regex anchor would trip over.
 */
async function grantActionAll(page: Page, row: Locator, action: string): Promise<void> {
	const cell = row.locator('.node-action').filter({
		has: page.locator('.node-action-label', { hasText: action })
	});
	await cell.locator('.scope-select-trigger').click();
	await page.getByRole('option', { name: 'All', exact: true }).click();
	await expect(cell.locator('.scope-select')).toHaveAttribute('data-status', 'all');
}

// ── The scenario ───────────────────────────────────────────────────────────

test('role templates: compose, enforce, propagate, detach', async ({ browser, request, page }) => {
	test.setTimeout(6 * 60_000);

	let docId = '';
	let operatorContext: BrowserContext | null = null;
	let operatorApi: APIRequestContext | null = null;

	// ── Arrange: the vault domain, the Ledger doctype, one seeded row ────
	await phase('arrange: the vault domain and the Ledger doctype with a hidden field', async () => {
		await postJson(
			request,
			'/Api/core/Domain',
			{
				id: DOMAIN,
				description: 'E2E role templates: a composed role follows its template.',
				color: '#00695C'
			},
			'creating the vault domain'
		);

		await postJson(
			request,
			'/Api/core/DocType',
			{
				domain: DOMAIN,
				doctype: DOCTYPE,
				description: 'Ledger rows carry one confidential field.',
				schema_version: 1,
				display_name: '{{ name }}',
				fields: {
					[VISIBLE_FIELD]: { type: 'string', title: 'Name', required: true },
					[HIDDEN_FIELD]: {
						type: 'string',
						title: 'Secret note',
						tags: [HIDDEN_TAG]
					}
				}
			},
			'registering the Ledger doctype'
		);

		const created = await postJson(
			request,
			`/Api/${DOMAIN}/${DOCTYPE}`,
			{
				[VISIBLE_FIELD]: VISIBLE_VALUE_INITIAL,
				[HIDDEN_FIELD]: HIDDEN_VALUE
			},
			'creating the seeded Ledger row'
		);
		docId = String(created.meta.id);
	});

	// ── Authoring: create the template through the templates page ────────
	await phase('templates page: the admin creates the template through the dialog', async () => {
		await page.goto('/Configure/access/templates');
		await expect(page.getByRole('heading', { name: 'Role templates' })).toBeVisible();

		await page.getByRole('button', { name: 'New template' }).click();
		const dialog = page.getByRole('dialog');
		await dialog.getByLabel('Name', { exact: true }).fill(TEMPLATE_NAME);
		await dialog.getByLabel('Label').fill(TEMPLATE_LABEL);
		await dialog.getByLabel(/Description/).fill('Read access to vault Ledger rows for operators.');
		await dialog.getByRole('button', { name: 'Create template' }).click();
		await expect(dialog).toBeHidden();

		// The create selects the new template: the nav carries it with the
		// rights count the empty template starts at.
		const navItem = page.locator('.tpl-nav-item').filter({ hasText: TEMPLATE_LABEL });
		await expect(navItem).toBeVisible();
		await expect(navItem).toContainText('0 rights');
	});

	await phase('templates page: the matrix grants read on Ledger and the save lands', async () => {
		const row = await openLedgerMatrixRow(page);
		await grantActionAll(page, row, 'Read');

		await page.getByRole('button', { name: 'Save', exact: true }).click();
		// A clean save re-baselines: the Save button disables again.
		await expect(page.getByRole('button', { name: 'Save', exact: true })).toBeDisabled();
		await expect(page.locator('.tpl-nav-item').filter({ hasText: TEMPLATE_LABEL })).toContainText(
			'1 rights'
		);
	});

	// ── Composition: the new-role dialog starts from the template ────────
	await phase('roles page: the dialog composes vault_operator from the template', async () => {
		await page.goto('/Configure/access/roles');
		await expect(page.getByRole('heading', { name: 'Roles' })).toBeVisible();

		await page.getByRole('button', { name: 'New role' }).click();
		const dialog = page.getByRole('dialog');
		await dialog.getByLabel('Name', { exact: true }).fill(ROLE_NAME);
		await dialog.getByLabel('Level').fill('30');
		await dialog.getByLabel(/Description/).fill('Runs the vault ledger.');
		await dialog.getByRole('button', { name: 'Next' }).click();

		// Step 2 defaults to the composed start when templates exist. Pick
		// the one template; the merged preview reads the template content.
		const templatesRadio = dialog.getByRole('radio', { name: /Templates/ });
		await expect(templatesRadio).toBeChecked();
		const pick = dialog.locator('.tpl-pick').filter({ hasText: TEMPLATE_LABEL });
		await expect(pick).toBeVisible();
		await pick.click();
		await expect(
			dialog.getByText('Merged: 1 right(s) across 1 doctype(s)')
		).toBeVisible();

		await dialog.getByRole('button', { name: 'Create role' }).click();
		await expect(dialog).toBeHidden();
	});

	await phase('roles page: the composed role renders badge, strip and merged matrix', async () => {
		// createRole selects the new role; the editor shows the composed mode.
		await expect(page.locator('.rbac-mode-badge')).toContainText('Composed');

		const strip = page.locator('.rbac-strip:not(.rbac-strip-custom)');
		await expect(strip).toBeVisible();
		await expect(strip).toContainText(TEMPLATE_LABEL);
		await expect(strip).toContainText('1 rights');

		const row = await openLedgerMatrixRow(page);
		await expect(
			row.locator('.node-action').filter({ hasText: 'Read' }).locator('.scope-select')
		).toHaveAttribute('data-status', 'all');
	});

	// ── Enforcement baseline: the operator, as the template grants ───────
	await phase('arrange: the operator account holds the composed role and a session', async () => {
		const operator = await createAccountWithRole(request, OPERATOR_EMAIL, OPERATOR_NAME, ROLE_REF);

		operatorContext = await browser.newContext({
			storageState: { cookies: [], origins: [] }
		});
		const operatorPage = await operatorContext.newPage();
		await loginThroughUi(operatorPage, OPERATOR_EMAIL, operator.tempPassword);
		operatorApi = operatorContext.request;
	});

	await phase('enforcement: the masked read omits the field and the create is refused', async () => {
		const api = operatorApi as APIRequestContext;
		const read = await getJson(api, `/Api/${DOMAIN}/${DOCTYPE}/${docId}`, 'the operator read');
		expect(read.data[VISIBLE_FIELD]).toBe(VISIBLE_VALUE_INITIAL);
		expect(
			read.data[HIDDEN_FIELD],
			'the hidden field must be absent from the masked read body'
		).toBeUndefined();

		const create = await api.post(`/Api/${DOMAIN}/${DOCTYPE}`, {
			headers: CSRF_HEADERS,
			data: { [VISIBLE_FIELD]: 'premature row' }
		});
		expect(
			create.status(),
			'the create must be refused while the template only grants read'
		).toBe(403);
	});

	// ── Propagation: widen the template, confirm the impact, fan out ─────
	await phase('templates page: the widened save previews the impact and updates the role', async () => {
		await page.goto(`/Configure/access/templates?template=${TEMPLATE_NAME}`);
		const navItem = page.locator('.tpl-nav-item').filter({ hasText: TEMPLATE_LABEL });
		await expect(navItem).toBeVisible();

		const row = await openLedgerMatrixRow(page);
		await grantActionAll(page, row, 'Create');

		await page.getByRole('button', { name: 'Save', exact: true }).click();

		// The template is in use: the save defers behind the impact preview.
		const impact = page.getByRole('dialog');
		await expect(impact.getByRole('heading', { name: /Ledger reader/ })).toBeVisible();
		await expect(
			impact.getByText('The save updates 1 composed role(s) · 1 member(s).')
		).toBeVisible();
		await impact.getByRole('button', { name: 'Save & update 1 role(s)' }).click();
		await expect(impact).toBeHidden();

		await expect(page.getByRole('button', { name: 'Save', exact: true })).toBeDisabled();
		await expect(navItem).toContainText('2 rights');
	});

	await phase('propagation: the role re-merged and the live session gained the right', async () => {
		const role = await getJson(request, `/Api/iam/Roles/${ROLE_REF}`, 'the composed role');
		expect(role.data.template_refs).toEqual([TEMPLATE_NAME]);
		// The server-merged rights: read + create on vault.Ledger.
		const permissions = role.data.permissions as Array<{ action: string; on: string }>;
		expect(
			permissions.some((p) => p.action === 'read' && p.on === `${DOMAIN}.${DOCTYPE}`),
			'the merged permissions carry the read line'
		).toBe(true);
		expect(
			permissions.some((p) => p.action === 'create' && p.on === `${DOMAIN}.${DOCTYPE}`),
			'the merged permissions carry the propagated create line'
		).toBe(true);
		// The tags merged from the template's fail-closed default.
		expect(role.data.visible_tags).toEqual({ '*.*': ['default'] });

		// Fan-out: the operator's session holds the new right with no
		// re-login — the create that was refused above now lands.
		const created = await postJson(
			operatorApi as APIRequestContext,
			`/Api/${DOMAIN}/${DOCTYPE}`,
			{ [VISIBLE_FIELD]: 'Operator row' },
			'the operator creates a Ledger row after the propagation'
		);
		expect(String(created.meta.id)).toBeTruthy();
	});

	// ── Authority boundaries: the sad-path writes ─────────────────────────
	await phase('authority: the referenced delete and the ambiguous writes are refused', async () => {
		// A referenced template cannot be deleted.
		const deleted = await request.delete(`/Api/iam/RoleTemplate/${TEMPLATE_REF}`, {
			headers: CSRF_HEADERS
		});
		const deleteBody = await deleted.text();
		expect(deleted.status(), 'the referenced delete must answer 409').toBe(409);
		expect(deleteBody, 'the refusal carries the template_in_use code').toContain(
			'template_in_use'
		);

		// A write that names templates AND carries rights is ambiguous.
		const ambiguous = await request.patch(`/Api/iam/Roles/${ROLE_REF}`, {
			headers: CSRF_HEADERS,
			data: {
				template_refs: [TEMPLATE_NAME],
				permissions: [{ action: 'read', on: `${DOMAIN}.${DOCTYPE}` }]
			}
		});
		const ambiguousBody = await ambiguous.text();
		expect(ambiguous.status(), 'the refs+rights write must answer 422').toBe(422);
		expect(ambiguousBody, 'the refusal carries the ambiguous_composition code').toContain(
			'ambiguous_composition'
		);

		// A ref that names no template is unknown.
		const unknown = await request.patch(`/Api/iam/Roles/${ROLE_REF}`, {
			headers: CSRF_HEADERS,
			data: { template_refs: ['nope_missing'] }
		});
		const unknownBody = await unknown.text();
		expect(unknown.status(), 'the unknown ref must answer 422').toBe(422);
		expect(unknownBody, 'the refusal carries the unknown_template code').toContain(
			'unknown_template'
		);
	});

	// ── Detach: the editor flow turns the role custom ─────────────────────
	await phase('roles page: the detach flow records the provenance', async () => {
		await page.goto(`/Configure/access/roles?role=${ROLE_NAME}`);
		await expect(page.locator('.rbac-mode-badge')).toContainText('Composed');

		await page.locator('.rbac-detach-btn').click();
		const confirmDialog = page.getByRole('dialog');
		await expect(confirmDialog.getByText('Detach from templates?')).toBeVisible();
		await confirmDialog.getByRole('button', { name: 'Detach role' }).click();

		// The custom provenance strip replaces the composed one; the badge
		// reads Custom once the refreshed role lands.
		const customStrip = page.locator('.rbac-strip-custom');
		await expect(customStrip).toBeVisible();
		await expect(customStrip).toContainText('Custom role');
		await expect(customStrip).toContainText(/Derived from/);
		await expect(customStrip).toContainText(TEMPLATE_LABEL);
		await expect(page.locator('.rbac-mode-badge')).toContainText('Custom');
	});

	await phase(
		'detach: the role is custom with materialized rights and the template is free',
		async () => {
			const role = await getJson(request, `/Api/iam/Roles/${ROLE_REF}`, 'the detached role');
			expect(role.data.template_refs).toEqual([]);
			const derivedFrom = role.data.derived_from as { refs?: string[] } | null;
			expect(derivedFrom?.refs ?? []).toContain(TEMPLATE_NAME);
			// The rights stay materialized: the create line the template granted.
			const permissions = role.data.permissions as Array<{ action: string; on: string }>;
			expect(
				permissions.some((p) => p.action === 'create' && p.on === `${DOMAIN}.${DOCTYPE}`),
				'the detached role keeps the materialized rights'
			).toBe(true);

			// With no referencing role, the template deletes; then it is gone.
			const deleted = await request.delete(`/Api/iam/RoleTemplate/${TEMPLATE_REF}`, {
				headers: CSRF_HEADERS
			});
			const deleteBody = await deleted.text();
			expect(
				deleted.ok(),
				`the unreferenced template must delete (HTTP ${deleted.status()}): ${deleteBody.slice(0, 300)}`
			).toBe(true);
			const gone = await request.get(`/Api/iam/RoleTemplate/${TEMPLATE_REF}`);
			// A soft delete leaves a tombstone: the read answers 410 Gone.
			expect(gone.status(), 'the deleted template must answer 410 Gone').toBe(410);
		}
	);

	await phase('teardown: close the scenario contexts', async () => {
		await operatorContext?.close();
	});
});
