<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, fn, fireEvent, userEvent, waitFor, within } from 'storybook/test';
	import Grid from '$lib/grid/Grid.svelte';
	import { MockDataDriver } from '$lib/datasource/MockDriver.js';
	import { MockDataSource } from '$lib/datasource/MockDataSource.js';
	import * as m from '$lib/paraglide/messages';
	import { DataSourceError } from '$lib/datasource/types.js';
	import { setPermissions } from '$lib/permissions.svelte';
	import { parseDoctypeDef, type DoctypeDef } from '$lib/doctype/types.js';
	import type { GridColumn } from '$lib/grid/types.js';
	import type { ArtifactGrant } from '$lib/artifacts.js';
	import type { DataSource } from '$lib/datasource/interface.js';
	import { wallToUtcIso, type Wall } from '$lib/zonedTime.js';
	import { displayTimezone } from '$lib/settings.svelte';
	import { dismissToast, getToasts } from '$lib/toast.svelte';
	import { getWebSocketClient } from '$lib/websocket.svelte.js';

	/**
	 * Feed one frame to the shared WebSocket client's dispatcher — the same
	 * entry point the socket's `message` handler uses. The client is a
	 * singleton, so the grid's live subscription is the one that receives it.
	 */
	function injectFrame(event: Record<string, unknown>): void {
		(getWebSocketClient() as unknown as { handleMessage: (data: string) => void }).handleMessage(
			JSON.stringify(event)
		);
	}

	// The edit affordances gate on the viewer's `update` grant — the module
	// grants everything so the editing stories can drive the write path.
	setPermissions({ '*.*': ['*'] });

	/**
	 * A purpose-built fixture driver — 8 `crm.GridDeal` rows shaped like the
	 * design mock's opportunity board (title, status enum, money, integer,
	 * computed fx, date, boolean) plus the full editable-type set the
	 * editing stories walk through: longtext, datetime, period, dateperiod,
	 * duration, reference, colour, url. The grid stories do not reuse
	 * `crm.Deal`: the boolean column and the state variety (nulls, mixed
	 * statuses) need their own seed, and a distinct doctype sidesteps the
	 * storybook page's shared doctype-views cache (the `DocumentCard`
	 * stories rule).
	 */
	function makeGridDriver(): MockDataDriver {
		const d = new MockDataDriver();
		// The reference target — three contacts the `owner` picker searches.
		// The `search` template makes the corpus searchable (the D3 rule: no
		// template matches nothing), and `name` doubles as the display label.
		d.registerDoctype('crm', 'GridContact', {
			doctype: 'GridContact',
			domain: 'crm',
			icon: 'user',
			color: '#7986CB',
			fields: {
				name: { key: 'name', type: 'string', title: 'Nom', required: true }
			},
			search: '{{ name }}',
			children: [],
			actions: []
		});
		void d.domain('crm').doctype('GridContact', [
			{ id: 'crm.GridContact.1', name: 'Thomas Lefèvre' },
			{ id: 'crm.GridContact.2', name: 'Nina Bergström' },
			{ id: 'crm.GridContact.3', name: 'Paulo Mendes' }
		]);
		d.registerDoctype('crm', 'GridDeal', {
			doctype: 'GridDeal',
			domain: 'crm',
			icon: 'handshake',
			color: '#FF9800',
			fields: {
				title: { key: 'title', type: 'string', title: 'Opportunité', required: true },
				status: {
					key: 'status',
					type: 'enum',
					title: 'Statut',
					values: [
						{ key: 'needs', color: '#6e93e0', label: 'Besoins identifiés' },
						{ key: 'framing', color: '#3fb39a', label: 'Cadrage' },
						{ key: 'pilot', color: '#f0a830', label: 'Pilote' },
						{ key: 'review', color: '#f08c3a', label: 'Bilan pilote' },
						{ key: 'quote', color: '#e8743b', label: 'Devis envoyé' }
					]
				},
				value: { key: 'value', type: 'money', title: 'CA prévisionnel', currency: 'USD' },
				probability: {
					key: 'probability',
					type: 'integer',
					title: 'Probabilité',
					min: 0,
					max: 100
				},
				weighted: { key: 'weighted', type: 'data', title: 'CA pondéré', compute: 'x' },
				close_date: { key: 'close_date', type: 'date', title: 'Clôture prévue' },
				due_at: { key: 'due_at', type: 'datetime', title: 'Échéance' },
				term: { key: 'term', type: 'period', title: 'Période' },
				sprint: { key: 'sprint', type: 'dateperiod', title: 'Sprint' },
				effort: { key: 'effort', type: 'duration', title: 'Effort' },
				owner: {
					key: 'owner',
					type: 'reference',
					title: 'Responsable',
					doctype: 'crm.GridContact'
				},
				owner_name: {
					key: 'owner_name',
					type: 'string',
					title: 'Responsable — nom',
					replicate: { via: 'owner', field: 'name' }
				},
				tint: { key: 'tint', type: 'color', title: 'Couleur' },
				notes: { key: 'notes', type: 'longtext', title: 'Notes' },
				site: { key: 'site', type: 'url', title: 'Site' },
				won: { key: 'won', type: 'boolean', title: 'Gagné' }
			},
			children: [],
			actions: []
		});
		void d.domain('crm').doctype('GridDeal', [
			{
				id: 'crm.GridDeal.1',
				title: 'Déploiement plateforme qualité Meridian',
				status: 'review',
				value: { value: '130000', currency: 'USD' },
				probability: 50,
				weighted: 65000,
				close_date: '2027-01-31',
				due_at: '2027-01-15T17:00:00Z',
				term: { start: '2026-11-01T00:00:00Z', end: '2027-01-31T23:59:59Z' },
				sprint: { start: '2026-12-01', end: '2026-12-21' },
				effort: 5400,
				owner: 'crm.GridContact.1',
				owner_name: 'Thomas Lefèvre',
				tint: '#3FB39A',
				notes: 'Client souhaite un pilote sur deux sites avant signature.',
				site: 'https://meridian.example.com',
				won: false
			},
			{
				id: 'crm.GridDeal.2',
				title: 'Audit achats Groupe Vallon',
				status: 'quote',
				value: { value: '45000', currency: 'EUR' },
				probability: 80,
				weighted: 36000,
				close_date: '2026-12-20',
				due_at: '2026-12-18T09:30:00Z',
				sprint: { start: '2026-12-01', end: '2026-12-14' },
				effort: 9000,
				owner: 'crm.GridContact.2',
				tint: '#6E93E0',
				notes: 'Devis à remettre avant le comité achats de janvier.',
				won: false
			},
			{
				id: 'crm.GridDeal.3',
				title: 'Accompagnement certification NovaSyg',
				status: 'needs',
				value: { value: '85000', currency: 'USD' },
				probability: 10,
				weighted: 8500,
				close_date: '2027-03-31',
				effort: 16200,
				owner: 'crm.GridContact.3',
				won: false
			},
			{
				id: 'crm.GridDeal.4',
				title: 'Refonte reporting Atelier Garnier',
				status: 'framing',
				value: { value: '32000', currency: 'USD' },
				probability: 25,
				weighted: 8000,
				close_date: '2027-02-15',
				term: { start: '2027-01-01T00:00:00Z', end: '2027-02-15T23:59:59Z' },
				effort: 7200,
				tint: '#F0A830',
				won: false
			},
			{
				id: 'crm.GridDeal.5',
				title: 'Migration ERP Brasserie du Port',
				status: 'pilot',
				value: { value: '68000', currency: 'EUR' },
				probability: 40,
				weighted: 27200,
				close_date: '2027-02-28',
				due_at: '2027-02-01T08:00:00Z',
				sprint: { start: '2027-01-04', end: '2027-01-29' },
				effort: 27000,
				owner: 'crm.GridContact.1',
				won: false
			},
			{
				id: 'crm.GridDeal.6',
				title: 'Automatisation factures Optilog',
				status: 'quote',
				value: { value: '24500', currency: 'USD' },
				probability: 90,
				weighted: 19600,
				close_date: '2026-12-15',
				due_at: '2026-12-10T12:00:00Z',
				effort: 3600,
				owner: 'crm.GridContact.2',
				tint: '#E8743B',
				notes: 'Le pilote facturation tourne — 340 factures traitées.',
				site: 'https://optilog.example.com',
				won: true
			},
			{
				id: 'crm.GridDeal.7',
				title: 'Tableau de bord RH Sélène',
				status: 'needs',
				value: { value: '15000', currency: 'USD' },
				probability: 10,
				weighted: 1500,
				close_date: '2027-04-30',
				effort: 1800,
				won: false
			},
			{
				id: 'crm.GridDeal.8',
				title: 'Portail fournisseurs Delta',
				status: 'framing',
				value: { value: '97000', currency: 'USD' },
				probability: 30,
				weighted: 29100,
				term: { start: '2026-12-01T00:00:00Z', end: '2027-03-31T23:59:59Z' },
				effort: 45000,
				owner: 'crm.GridContact.3',
				won: false
			}
		]);
		void d.domain('core').doctype('DocType', [
			{ id: 'crm.GridDeal', doctype: 'GridDeal', domain: 'crm' },
			{
				id: 'crm.GridContact',
				doctype: 'GridContact',
				domain: 'crm',
				color: '#7986CB',
				search: '{{ name }}'
			}
		]);
		return d;
	}

	const gridDriver = makeGridDriver();

	function defFor(qualified: string): DoctypeDef {
		const raw = gridDriver.getDoctypeDefinition(qualified);
		if (!raw) throw new Error(`Missing doctype definition for ${qualified}`);
		return parseDoctypeDef(raw);
	}

	const dealDef = defFor('crm.GridDeal');

	/** The resolved column set — the host's `resolveColumnLabel` + sortable
	 *  resolution collapsed to literals for the fixture. */
	const dealColumns: GridColumn[] = [
		{ key: 'title', label: 'Opportunité', width: '300px', sortable: true },
		{ key: 'status', label: 'Statut', width: '180px', sortable: true },
		{
			key: 'value',
			label: 'CA prévisionnel',
			width: '260px',
			align: 'right',
			sortable: true
		},
		{
			key: 'probability',
			label: 'Probabilité',
			width: '120px',
			align: 'right',
			sortable: true
		},
		{ key: 'weighted', label: 'CA pondéré', width: '160px', align: 'right' },
		{ key: 'close_date', label: 'Clôture prévue', width: '140px', sortable: true },
		{ key: 'won', label: 'Gagné', width: '96px', align: 'center', editable: false }
	];

	/**
	 * Every editable type in one strip — the manual playground. The grid
	 * treats a writable column as editable unless `false`; the fixture's
	 * `weighted` (`data`) column stays read-only behind its fx badge.
	 */
	const allTypeColumns: GridColumn[] = [
		{ key: 'title', label: 'Opportunité', width: '240px' },
		{ key: 'status', label: 'Statut', width: '170px' },
		{ key: 'value', label: 'CA prévisionnel', width: '180px', align: 'right' },
		{ key: 'probability', label: 'Probabilité', width: '120px', align: 'right' },
		{ key: 'close_date', label: 'Clôture', width: '150px' },
		{ key: 'due_at', label: 'Échéance', width: '200px' },
		{ key: 'term', label: 'Période', width: '220px' },
		{ key: 'sprint', label: 'Sprint', width: '200px' },
		{ key: 'effort', label: 'Effort', width: '130px', align: 'right' },
		{ key: 'owner', label: 'Responsable', width: '180px' },
		{ key: 'tint', label: 'Couleur', width: '130px' },
		{ key: 'notes', label: 'Notes', width: '240px' },
		{ key: 'site', label: 'Site', width: '200px' },
		{ key: 'weighted', label: 'CA pondéré', width: '160px', align: 'right' },
		{ key: 'won', label: 'Gagné', width: '96px', align: 'center' }
	];

	/** The paste story's strip — string, enum, and money columns plus the
	 *  computed read-only one the paste must skip. */
	const pasteColumns: GridColumn[] = [
		{ key: 'title', label: 'Opportunité', width: '240px' },
		{ key: 'status', label: 'Statut', width: '170px' },
		{ key: 'value', label: 'CA prévisionnel', width: '180px', align: 'right' },
		{ key: 'weighted', label: 'CA pondéré', width: '160px', align: 'right' }
	];

	/** The frozen-scroll strip — one frozen column plus enough wide columns
	 *  to force horizontal scrolling inside the story's fixed-width frame. */
	const frozenStrip: GridColumn[] = [
		{ key: 'title', label: 'Opportunité', width: '300px' },
		{ key: 'status', label: 'Statut', width: '260px' },
		{ key: 'value', label: 'CA prévisionnel', width: '280px', align: 'right' },
		{ key: 'probability', label: 'Probabilité', width: '220px', align: 'right' },
		{ key: 'close_date', label: 'Clôture prévue', width: '260px' },
		{ key: 'won', label: 'Gagné', width: '160px', align: 'center' }
	];

	/** The editing stories' strips — one editor column, always data-col 0. */
	const one = (
		key: string,
		label: string,
		width: string,
		extra?: Partial<GridColumn>
	): GridColumn[] => [{ key, label, width, ...extra }];

	/** The editing stories' arg set — a fresh driver, one strip, the schema. */
	function storyArgs(
		bundle: { driver: MockDataDriver; ds: DataSource<Record<string, unknown>> },
		columns?: GridColumn[]
	) {
		return {
			columns: columns ?? allTypeColumns,
			datasource: bundle.ds,
			doctype: dealDef,
			driver: bundle.driver,
			rowKey: (item: unknown) => String((item as Record<string, unknown>).id),
			onRowClick: fn()
		};
	}

	/**
	 * The 422 story's arg set — the same fresh driver, but `doc(id).update`
	 * rejects with the backend's conflict error when the title carries the
	 * trigger word. `Object.create` keeps the datasource's prototype chain:
	 * only the one method shadows.
	 */
	function errorStoryArgs() {
		const bundle = editDriver();
		const failing = Object.create(bundle.ds) as DataSource<Record<string, unknown>>;
		failing.doc = (id: string) => {
			const ref = bundle.ds.doc(id);
			const wrapped = Object.create(ref);
			wrapped.update = (diff: unknown) => {
				const title = (diff as Record<string, unknown>).title;
				if (typeof title === 'string' && title.toLowerCase().includes('boom')) {
					return Promise.reject(new DataSourceError(422, 'Ce titre est déjà pris'));
				}
				return ref.update(diff);
			};
			return wrapped;
		};
		return storyArgs({ driver: bundle.driver, ds: failing }, one('title', 'Opportunité', '280px'));
	}

	/** The new-row stories' strip — the required title, an enum, and a
	 *  money column (enough to stage a partial draft). */
	const newColumns: GridColumn[] = [
		{ key: 'title', label: 'Opportunité', width: '240px' },
		{ key: 'status', label: 'Statut', width: '170px' },
		{ key: 'value', label: 'CA prévisionnel', width: '180px', align: 'right' }
	];

	/**
	 * The new-row stories' arg set — the ghost line on. `failCreate`
	 * shadows `create` with a 422 rejection for the invalid-state story.
	 * The plays assert through the store (row counts, content) — the mock
	 * keeps insertion order with no sort, so a created row appends.
	 */
	function newRowArgs(failCreate = false) {
		const bundle = editDriver();
		const ds = Object.create(bundle.ds) as DataSource<Record<string, unknown>>;
		if (failCreate) {
			ds.create = (content: Record<string, unknown>) => {
				const title = String(content.title ?? '');
				if (title.toLowerCase().includes('boom')) {
					return Promise.reject(
						new DataSourceError(422, 'Ce titre est déjà pris', [
							{ field: 'title', message: 'Ce titre est déjà pris', code: 'unique' }
						])
					);
				}
				return bundle.ds.create(content);
			};
		}
		return { ...storyArgs({ driver: bundle.driver, ds }, newColumns), allowCreate: true };
	}

	/** The draft row's cells — the ghost create line above the buffer. */
	function newCell(canvasElement: HTMLElement, c: number): HTMLElement {
		return canvasElement.querySelector('[data-row="-1"]' + `[data-col="${c}"]`)!;
	}

	/** The store's document count — the create's observable outcome. */
	async function rowCount(ds: DataSource<unknown>): Promise<number> {
		const res = await ds.list();
		return res.meta.count;
	}

	/** The created document's id, found by a title the play just wrote. */
	async function createdId(ds: DataSource<unknown>, title: string): Promise<string> {
		const res = await ds.list();
		const hit = res.data.find((item) => (item.data as Record<string, unknown>).title === title);
		if (!hit) throw new Error(`No created document with title "${title}"`);
		return hit.meta.id;
	}

	/** A driver with the GridDeal schema and zero documents — the empty state. */
	function makeEmptyDriver(): MockDataDriver {
		const d = new MockDataDriver();
		const source = makeGridDriver();
		const raw = source.getDoctypeDefinition('crm.GridDeal');
		if (raw) d.registerDoctype('crm', 'GridDeal', raw);
		void d.domain('core').doctype('DocType', []);
		return d;
	}

	/**
	 * A fresh driver + datasource per editing story — each story mutates its
	 * own store, so the plays never read another story's writes and the
	 * shared `gridDriver` keeps its seed for the read-only stories.
	 */
	function editDriver(): { driver: MockDataDriver; ds: DataSource<Record<string, unknown>> } {
		const driver = makeGridDriver();
		const ds = driver.domain('crm').doctype('GridDeal') as unknown as DataSource<
			Record<string, unknown>
		>;
		return { driver, ds };
	}

	/**
	 * The child-create fixture — a `GridProject` aggregate whose definition
	 * declares the `tasks` children entry, and a `GridTask` member
	 * (`member_of: GridProject`). The ghost row's create resolves the
	 * relation key from the parent definition and routes through the nested
	 * route, so the fixture mirrors both sides of the composition link.
	 */
	function makeChildDriver(): MockDataDriver {
		const d = new MockDataDriver();
		d.registerDoctype('crm', 'GridProject', {
			doctype: 'GridProject',
			domain: 'crm',
			icon: 'folder',
			fields: {
				name: { key: 'name', type: 'string', title: 'Projet', required: true }
			},
			search: '{{ name }}',
			children: { tasks: { doctype: 'GridTask', collection: true } },
			actions: []
		});
		void d.domain('crm').doctype('GridProject', [
			{ id: 'crm.GridProject.1', name: 'Site vitrine' },
			{ id: 'crm.GridProject.2', name: 'Refonte intranet' }
		]);
		d.registerDoctype('crm', 'GridTask', {
			doctype: 'GridTask',
			domain: 'crm',
			icon: 'check-square',
			member_of: 'GridProject',
			fields: {
				title: { key: 'title', type: 'string', title: 'Tâche', required: true },
				done: { key: 'done', type: 'boolean', title: 'Faite' }
			},
			search: '{{ title }}',
			children: [],
			actions: []
		});
		void d.domain('crm').doctype('GridTask', [
			{ id: 'crm.GridProject.1.tasks.1', title: 'Maquette accueil', done: false },
			{ id: 'crm.GridProject.2.tasks.1', title: 'Audit contenu', done: true }
		]);
		void d.domain('core').doctype('DocType', [
			{ id: 'crm.GridProject', doctype: 'GridProject', domain: 'crm' },
			{ id: 'crm.GridTask', doctype: 'GridTask', domain: 'crm' }
		]);
		return d;
	}

	/** The child-create stories' schema + arg set — the task doctype, a
	 *  title/done strip WITHOUT the parent column (the grid appends it), and
	 *  the ghost line on. */
	function childStoryArgs() {
		const driver = makeChildDriver();
		const raw = driver.getDoctypeDefinition('crm.GridTask');
		if (!raw) throw new Error('Missing GridTask definition');
		const ds = driver.domain('crm').doctype('GridTask') as unknown as DataSource<
			Record<string, unknown>
		>;
		return {
			columns: [
				{ key: 'title', label: 'Tâche', width: '260px' },
				{ key: 'done', label: 'Faite', width: '110px', align: 'center' }
			] as GridColumn[],
			datasource: ds,
			doctype: parseDoctypeDef(raw),
			driver,
			rowKey: (item: unknown) => String((item as Record<string, unknown>).id),
			allowCreate: true
		};
	}

	/** Read one row's content back through a datasource. */
	async function stored(ds: DataSource<unknown>, id: string): Promise<Record<string, unknown>> {
		const res = await ds.doc(id).show();
		return res.data as Record<string, unknown>;
	}

	/** Wait long enough for the page fetch to settle. */
	const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

	/**
	 * The file-cell story's fixture — a `GridDoc` doctype carrying a `file`
	 * field. The story passes a synthetic `fetchArtifact` so the dense
	 * `FileCell` resolves the filename without a network call.
	 */
	const FILE_ARTIFACT_ID = '06H2QPNSDGX7PGWN6WGTDYXABM';

	function syntheticArtifactFetch(id: string): Promise<ArtifactGrant> {
		return Promise.resolve({ id, filename: 'logo.png', url: '/A/x' });
	}

	function makeFileDriver(): {
		driver: MockDataDriver;
		ds: DataSource<Record<string, unknown>>;
	} {
		const d = new MockDataDriver();
		d.registerDoctype('crm', 'GridDoc', {
			doctype: 'GridDoc',
			domain: 'crm',
			fields: {
				name: { key: 'name', type: 'string', title: 'Nom', required: true },
				f_file: { key: 'f_file', type: 'file', title: 'Pièce jointe' }
			},
			children: [],
			actions: []
		});
		void d
			.domain('crm')
			.doctype('GridDoc', [{ id: 'crm.GridDoc.1', name: 'Spécimen A', f_file: FILE_ARTIFACT_ID }]);
		const ds = d.domain('crm').doctype('GridDoc') as unknown as DataSource<Record<string, unknown>>;
		return { driver: d, ds };
	}

	/** A body row's gutter cell — the row's commit-status indicator. */
	function gutterOf(canvasElement: HTMLElement, r: number): HTMLElement {
		const rows = canvasElement.querySelectorAll('.g-row:not(.g-head):not(.g-new)');
		return rows[r].querySelector('.gutter')!;
	}

	/**
	 * The lag stories' arg set — every write and create answers after `lag`
	 * ms, the client↔server gap made visible. `failOn` shadows both the
	 * update and the create with the same 422 (details + `unique` code, so
	 * the message renders through the validation catalogue) for titles
	 * carrying the trigger word — a duplicate title refuses on either path,
	 * as the backend would. The lag holds for manual edits too — after the
	 * play ends, the canvas keeps showing the spinner on every fresh
	 * commit, and a `boom` create still refuses on the ghost line.
	 */
	function lagStoryArgs(lag: number, failOn?: string) {
		const bundle = editDriver();
		const ds = Object.create(bundle.ds) as DataSource<Record<string, unknown>>;
		ds.doc = (id: string) => {
			const ref = bundle.ds.doc(id);
			const wrapped = Object.create(ref);
			wrapped.update = async (diff: unknown) => {
				await sleep(lag);
				const title = (diff as Record<string, unknown>).title;
				if (failOn && typeof title === 'string' && title.toLowerCase().includes(failOn)) {
					throw new DataSourceError(422, 'Ce titre est déjà pris', [
						{ field: 'title', message: 'Ce titre est déjà pris', code: 'unique' }
					]);
				}
				return ref.update(diff);
			};
			return wrapped;
		};
		ds.create = async (content: Record<string, unknown>) => {
			await sleep(lag);
			const title = String(content.title ?? '');
			if (failOn && title.toLowerCase().includes(failOn)) {
				throw new DataSourceError(422, 'Ce titre est déjà pris', [
					{ field: 'title', message: 'Ce titre est déjà pris', code: 'unique' }
				]);
			}
			return bundle.ds.create(content);
		};
		return { ...storyArgs(bundle, newColumns), datasource: ds, allowCreate: true };
	}

	const { Story } = defineMeta({
		title: 'Components/Data/Grid',
		component: Grid,
		tags: ['autodocs'],
		args: {
			columns: dealColumns,
			datasource: gridDriver.domain('crm').doctype('GridDeal'),
			doctype: dealDef,
			driver: gridDriver,
			rowKey: (item: unknown) => String((item as Record<string, unknown>).id),
			onRowClick: fn(),
			// The fixtures stay offline — the live WebSocket subscription is
			// production behaviour (in-place patches, the refresh chip).
			live: false
		}
	});
</script>

<!--
	The grid listing surface: one row per document, one column per field.
	Each story mirrors one slice of the design mock (the range selection,
	the frozen columns, the copy path).
-->

<Story
	name="Default"
	args={{ selectable: true, frozen: 1 }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		const canvas = within(canvasElement);
		// Eight data rows render (the header excluded by the data-row attrs).
		const cells = canvasElement.querySelectorAll('[role="gridcell"][data-row]');
		expect(cells.length).toBe(56); // 8 rows × 7 columns
		// The fx badge marks the computed column.
		const headers = [...canvasElement.querySelectorAll('[role="columnheader"]')];
		expect(
			headers.find((h) => h.textContent?.includes('CA pondéré'))?.querySelector('.fx')
		).toBeTruthy();
		// Layout guard: each body cell's left edge lines up with its header's —
		// they answer the finer drift cases (sticky offsets, padding).
		for (const c of [0, 1, 2, 6]) {
			const header = canvasElement.querySelector(
				`[role="columnheader"][aria-colindex="${c + 1}"]`
			)!;
			const cell = canvasElement.querySelector(`[data-row="0"][data-col="${c}"]`)!;
			const drift = Math.abs(
				header.getBoundingClientRect().left - cell.getBoundingClientRect().left
			);
			expect(drift).toBeLessThan(2);
		}
		// Track guard: the resolved template carries the gutter (48px), the
		// checkbox (40px), then every column width. A template missing the
		// gutter once shifted every cell one track left and wrapped the last
		// cell to a second line — header and body shift together there, so
		// neither the drift check nor the cell count can see it. The rows are
		// the grid containers (the wrapper only defines the custom property),
		// so the computed template reads off a row. Compared numerically with
		// sub-pixel slack: getComputedStyle reports used track sizes, and
		// Chromium's LayoutUnit snapping renders 48px as 47.998px on some
		// device scales — exact strings would flake per environment.
		const row = canvasElement.querySelector('.g-row:not(.g-head)')!;
		const tracks = getComputedStyle(row)
			.gridTemplateColumns.split(' ')
			.map((t) => Number.parseFloat(t));
		const expectedTracks = [48, 40, 300, 180, 260, 120, 160, 140, 96];
		expect(tracks).toHaveLength(expectedTracks.length);
		for (const [i, w] of expectedTracks.entries()) {
			expect(tracks[i]).toBeCloseTo(w, 1);
		}
		// A body row renders on one 40px line — a wrapped cell doubles it.
		expect(row.getBoundingClientRect().height).toBeCloseTo(40, 1);
		// The footer carries the row count — the grid scrolls, it does not
		// page, so the range form is gone.
		expect(canvas.getByText('8 rows')).toBeTruthy();
	}}
/>

<Story
	name="ResizableColumns"
	args={{ persistKey: 'facet.story.gridColWidths' }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		const key = 'facet.story.gridColWidths';
		localStorage.removeItem(key);
		const canvas = within(canvasElement);
		const handleOf = (label: string) =>
			canvas.getByText(label).closest('.g-cell')!.querySelector('.col-resizer') as HTMLElement;
		// The resolved template read off a body row — the same guard the
		// Default story runs, compared numerically for the LayoutUnit slack.
		const tracks = () =>
			getComputedStyle(canvasElement.querySelector('.g-row:not(.g-head)')!)
				.gridTemplateColumns.split(' ')
				.map((t) => Number.parseFloat(t));
		// Drag the title column's handle 80px right — the track follows the
		// pointer, and the drag end writes the per-view record.
		await userEvent.pointer([
			{ keys: '[MouseLeft>]', target: handleOf('Opportunité') },
			{ target: handleOf('Opportunité'), coords: { x: 80, y: 0 } },
			{ keys: '[/MouseLeft]' }
		]);
		expect(tracks()[1]).toBeCloseTo(380, 1);
		expect(JSON.parse(localStorage.getItem(key)!).colWidths).toEqual({ title: 380 });
		// A drag past the floor clamps at 80px instead of collapsing the
		// header; one past the ceiling clamps at 500px.
		await userEvent.pointer([
			{ keys: '[MouseLeft>]', target: handleOf('Statut'), coords: { x: 0, y: 0 } },
			{ target: handleOf('Statut'), coords: { x: -300, y: 0 } },
			{ keys: '[/MouseLeft]' }
		]);
		expect(tracks()[2]).toBeCloseTo(80, 1);
		await userEvent.pointer([
			{ keys: '[MouseLeft>]', target: handleOf('CA prévisionnel'), coords: { x: 0, y: 0 } },
			{ target: handleOf('CA prévisionnel'), coords: { x: 300, y: 0 } },
			{ keys: '[/MouseLeft]' }
		]);
		expect(tracks()[3]).toBeCloseTo(500, 1);
		// All three widths landed in one record, merged next to the filters
		// member the toolbar writes.
		expect(JSON.parse(localStorage.getItem(key)!).colWidths).toEqual({
			title: 380,
			status: 80,
			value: 500
		});
		localStorage.removeItem(key);
	}}
/>

<Story
	name="KeyboardAndRange"
	args={{ selectable: true, frozen: 1 }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// Click the first title cell — the focus collapses onto it.
		const first = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(first);
		expect(first.getAttribute('aria-selected')).toBe('true');
		// The press focuses the grid's own cell — never an inner control.
		expect(document.activeElement).toBe(first);
		// ArrowDown moves the focus; shift+arrows extend the range into a
		// 2×2 block (down to row 2, then up-left under shift re-anchors the
		// rectangle around both rows and both first columns).
		await userEvent.keyboard('{ArrowDown}');
		await userEvent.keyboard('{Shift>}{ArrowUp}{ArrowRight}{/Shift}');
		const selected = canvasElement.querySelectorAll('[aria-selected="true"]');
		expect(selected.length).toBe(4); // 2 rows × 2 columns
		// The DOM focus rides the selection — the focused element is the cell
		// the amber ring paints, and the user-agent outline stays off it (the
		// grid's own ring is the one focus indicator).
		const focusCell = canvasElement.querySelector('[data-row="0"][data-col="1"]')!;
		expect(document.activeElement).toBe(focusCell);
		expect(getComputedStyle(focusCell).outlineStyle).toBe('none');
		// The footer chip counts the range and its numeric stats.
		const chip = canvasElement.querySelector('.sel-chip');
		expect(chip?.textContent).toContain('4');
		// Escape clears the selection.
		await userEvent.keyboard('{Escape}');
		expect(canvasElement.querySelectorAll('[aria-selected="true"]').length).toBe(0);
	}}
/>

<Story
	name="GutterPeek"
	args={{ selectable: true, frozen: 1 }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Hovering a row's gutter swaps the line number for the open button
		// — the row's mouse path to the peek drawer.
		const gutter = gutterOf(canvasElement, 0);
		await userEvent.hover(gutter);
		const open = gutter.querySelector('.gutter-open')!;
		expect(open).toBeTruthy();
		// Clicking it routes through onRowClick — the same handler the
		// keyboard's Enter and Space take — with the row's item. The args
		// widen the mock to the prop's type, so the spy reads through a
		// local cast.
		const spy = args.onRowClick as unknown as { mock: { calls: unknown[][] } };
		await userEvent.click(open);
		expect(spy.mock.calls).toHaveLength(1);
		expect(spy.mock.calls[0][0]).toMatchObject({ id: 'crm.GridDeal.1' });
		// Leaving the gutter restores the plain line number.
		await userEvent.unhover(gutter);
		expect(gutter.querySelector('.gutter-open')).toBeNull();
		expect(gutter.textContent).toContain('1');
	}}
/>

<Story
	name="ModEnterPeek"
	args={{ selectable: true, frozen: 1 }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// ⌘↵ opens the peek drawer from any cell — here a writable one,
		// where plain Enter would open the editor instead. The args widen
		// the mock to the prop's type, so the spy reads through a local
		// cast.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		const spy = args.onRowClick as unknown as { mock: { calls: unknown[][] } };
		await userEvent.keyboard('{Meta>}{Enter}{/Meta}');
		expect(spy.mock.calls).toHaveLength(1);
		expect(spy.mock.calls[0][0]).toMatchObject({ id: 'crm.GridDeal.1' });
	}}
/>

<Story
	name="CopyTSV"
	args={{ selectable: true, frozen: 1 }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// Stub the clipboard — copyText prefers the async API.
		let copied = '';
		const writeText = async (text: string) => {
			copied = text;
		};
		Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true });
		// Select a 2×2 block: title + status on rows 1–2. userEvent.click has
		// no modifier option, so the extend is a raw shift-mousedown.
		await userEvent.click(canvasElement.querySelector('[data-row="0"][data-col="0"]')!);
		canvasElement
			.querySelector('[data-row="1"][data-col="1"]')!
			.dispatchEvent(new MouseEvent('mousedown', { shiftKey: true, bubbles: true }));
		await userEvent.keyboard('{Control>}c{/Control}');
		expect(copied).toBe(
			'Déploiement plateforme qualité Meridian\treview\n' + 'Audit achats Groupe Vallon\tquote'
		);
	}}
/>

<Story
	name="DragSelect"
	args={{ ...storyArgs(editDriver(), dealColumns.slice(0, 4)) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// A press on a cell arms the drag: a held-button pass over the cells
		// below extends the range — the mouse drag-select.
		const anchor = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		anchor.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0 }));
		const far = canvasElement.querySelector('[data-row="2"][data-col="1"]')!;
		far.dispatchEvent(new MouseEvent('mouseenter', { buttons: 1 }));
		await sleep(100); // the range paints on the flush after the dispatch
		expect(far.getAttribute('aria-selected')).toBe('true');
		// The press ends wherever the pointer is — the drag disarms.
		window.dispatchEvent(new MouseEvent('mouseup'));
		await sleep(50);
		const strayed = canvasElement.querySelector('[data-row="4"][data-col="3"]')!;
		strayed.dispatchEvent(new MouseEvent('mouseenter', { buttons: 1 }));
		await sleep(50);
		expect(strayed.getAttribute('aria-selected')).toBe('false');
		// An enum pick closes its editor under the held button. The press
		// belongs to the editor — the cells exposed underneath must not
		// sweep-select, and the pick commits as one cell. The listbox portals
		// to the document body, so the options live outside the canvas.
		const status = canvasElement.querySelector('[data-row="0"][data-col="1"]')!;
		await userEvent.dblClick(status);
		const option = [...document.querySelectorAll('.enum-opt')].find((b) =>
			b.textContent?.includes('Cadrage')
		)!;
		option.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0 }));
		await sleep(150);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.status).toBe('framing');
		const below = canvasElement.querySelector('[data-row="3"][data-col="0"]')!;
		below.dispatchEvent(new MouseEvent('mouseenter', { buttons: 1 }));
		await sleep(50);
		expect(below.getAttribute('aria-selected')).toBe('false');
		expect(canvasElement.querySelectorAll('[aria-selected="true"]').length).toBe(1);
		window.dispatchEvent(new MouseEvent('mouseup'));
	}}
/>

<Story
	name="FrozenColumns"
	args={{ selectable: true, frozen: 2 }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// With two frozen columns the sticky offsets start after gutter +
		// checkbox (88px): title at 88, status at 88 + 300.
		const headers = [...canvasElement.querySelectorAll('[role="columnheader"]')];
		const title = headers.find((h) => h.textContent?.includes('Opportunité'))!;
		const status = headers.find((h) => h.textContent?.includes('Statut'))!;
		expect((title as HTMLElement).style.left).toBe('88px');
		expect((status as HTMLElement).style.left).toBe('388px');
		expect(status.className).toContain('frozen-last');
		// The value column scrolls — no sticky left.
		const value = headers.find((h) => h.textContent?.includes('CA prévisionnel'))!;
		expect((value as HTMLElement).style.left).toBe('');
	}}
/>

<Story
	name="EmptyState"
	args={{
		datasource: makeEmptyDriver().domain('crm').doctype('GridDeal'),
		selectable: true,
		frozen: 1
	}}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// No rows — the empty message renders instead.
		expect(canvasElement.querySelectorAll('[role="gridcell"][data-row]').length).toBe(0);
		expect(canvasElement.textContent).toContain('No records');
	}}
/>

<Story
	name="HeaderSort"
	args={{ onSort: fn() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The sortable header reports clicks; the host owns the sort state.
		const headers = [...canvasElement.querySelectorAll('[role="columnheader"]')];
		const title = headers.find((h) => h.textContent?.includes('Opportunité'))!;
		await userEvent.click(title.querySelector('.head-sort')!);
		expect(args.onSort).toHaveBeenCalledWith('title');
		// The computed column is not sortable — no callback.
		const weighted = headers.find((h) => h.textContent?.includes('CA pondéré'))!;
		expect(weighted.querySelector('.head-sort')).toBeNull();
		await userEvent.click(weighted);
		expect(args.onSort).toHaveBeenCalledTimes(1);
	}}
/>

<Story
	name="FileCellResolvesFilename"
	args={(() => {
		const bundle = makeFileDriver();
		return {
			columns: [
				{ key: 'name', label: 'Nom', width: '240px' },
				{ key: 'f_file', label: 'Pièce jointe', width: '240px' }
			] as GridColumn[],
			datasource: bundle.ds,
			doctype: parseDoctypeDef(bundle.driver.getDoctypeDefinition('crm.GridDoc')!),
			driver: bundle.driver,
			rowKey: (item: unknown) => String((item as Record<string, unknown>).id),
			onRowClick: fn(),
			fetchArtifact: syntheticArtifactFetch
		};
	})()}
	play={async ({ canvasElement }) => {
		await sleep(400);
		const cell = canvasElement.querySelector('[data-row="0"][data-col="1"]')!;
		// The grid renders the filename, never the bare artifact id.
		await waitFor(() => expect(cell.textContent).toContain('logo.png'));
		expect(cell.textContent).not.toContain(FILE_ARTIFACT_ID);
	}}
/>

<Story
	name="SystemActorColumnsRenderPlainLabel"
	args={(() => {
		// A seeded row: the projection mirrors `system:seed` onto both actor
		// columns. A machine principal is not an `iam.Account` row, so the
		// actor cell renders the localized system label, never a capsule.
		const ds = new MockDataSource<Record<string, unknown>>('core', 'Currency', [
			{ id: '1', name: 'Euro', created_by: 'system', last_updated_by: 'system:seed' }
		]);
		const def = parseDoctypeDef({
			doctype: 'Currency',
			domain: 'core',
			fields: { name: { key: 'name', type: 'string', title: 'Nom' } },
			children: [],
			actions: []
		});
		return {
			columns: [
				{ key: 'name', label: 'Nom', width: '160px' },
				{ key: 'created_by', label: 'Créé par', width: '160px' },
				{ key: 'last_updated_by', label: 'Mis à jour par', width: '160px' }
			] as GridColumn[],
			datasource: ds as unknown as DataSource<Record<string, unknown>>,
			doctype: def,
			rowKey: (item: unknown) => String((item as Record<string, unknown>).id),
			onRowClick: fn()
		};
	})()}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// Both actor cells render the system label, never a capsule.
		await waitFor(() => {
			const created = canvasElement.querySelector('[data-row="0"][data-col="1"]')!;
			const updated = canvasElement.querySelector('[data-row="0"][data-col="2"]')!;
			expect(created.textContent).toContain(m.common_system());
			expect(updated.textContent).toContain(m.common_system());
		});
		expect(canvasElement.querySelector('[data-row="0"] .capsule')).toBeNull();
	}}
/>

// ═══════════════════════════════════════════════════════════════════════ // Editing stories — one
per cell editor, plus the flip, the 422 state, // and the undo. Each story drives a fresh driver, so
its writes never // leak into another story's seed. The edited column is always data-col 0. //
═══════════════════════════════════════════════════════════════════════

<Story
	name="TextEdit"
	args={{ ...storyArgs(editDriver(), one('title', 'Opportunité', '300px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Click the title cell, then type — the first char opens the editor
		// with that seed (type-to-replace), the rest fills the draft.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('Nouveau titre');
		// The editor is open over the cell — Enter commits and moves down.
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		expect(cell.textContent).toContain('Nouveau titre');
		// The PATCH went through the datasource — the mock store holds it.
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.title).toBe('Nouveau titre');
	}}
/>

<Story
	name="TextTypeReplacesSelectedCell"
	args={{ ...storyArgs(editDriver(), one('title', 'Opportunité', '300px')) }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// A single typed char on a selected cell REPLACES the old value — the
		// editor opens holding only that char, never `old + char` (UIX-10).
		// A real keypress delivers one keydown; assert the input is exactly it.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await fireEvent.keyDown(cell, { key: 'Z' });
		await sleep(50);
		const input = cell.querySelector<HTMLInputElement>('input.cell-input')!;
		expect(input.value).toBe('Z');
		expect(input.value).not.toContain('Opportunité');
	}}
/>

<Story
	name="ReplicatedCellInert"
	args={{ ...storyArgs(editDriver(), one('owner_name', 'Responsable — nom', '200px')) }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// A replicated field never edits — the server copies the value and a
		// write answers 422. The same gesture that opens a writable cell's
		// editor (the typed char in TextTypeReplacesSelectedCell) stays inert
		// here, and the cell keeps rendering the server-copied value.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('X');
		await sleep(50);
		expect(cell.querySelector('input.cell-input')).toBeNull();
		expect(cell.textContent).toContain('Thomas Lefèvre');
	}}
/>

<Story
	name="LongTextEdit"
	args={{ ...storyArgs(editDriver(), one('notes', 'Notes', '280px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the floating textarea on the current value. The
		// editor frame portals to the document body — a short grid's scroll
		// box would cut it — so the textarea lives outside the canvas. The
		// placement is synchronous; wait for the moved frame.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		await waitFor(() =>
			expect(document.querySelector('.cell-editor')?.parentElement).toBe(document.body)
		);
		const textarea = document.querySelector<HTMLTextAreaElement>('.cell-editor textarea')!;
		expect(textarea.value).toContain('pilote sur deux sites');
		// A bare Enter inserts a line; ⌘↵ commits.
		await userEvent.type(textarea, '{Enter}');
		await userEvent.type(textarea, 'Deuxième ligne.');
		await userEvent.keyboard('{Meta>}{Enter}{/Meta}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.notes).toBe(
			'Client souhaite un pilote sur deux sites avant signature.\nDeuxième ligne.'
		);
	}}
/>

<Story
	name="EnumEdit"
	args={{ ...storyArgs(editDriver(), one('status', 'Statut', '180px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the filter listbox on the declared values. The
		// listbox portals to the document body — a bottom-row cell never
		// clips it — so the list lives outside the canvas element.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		const input = cell.querySelector('input')!;
		// Typing narrows by key or label; Enter picks the highlighted one.
		// `devis` matches exactly one declared value (Devis envoyé).
		await userEvent.type(input, 'devis');
		const list = document.querySelector('[role="listbox"]')!;
		expect(list.querySelectorAll('.enum-opt').length).toBe(1);
		expect(list.textContent).toContain('Devis envoyé');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		expect(cell.textContent).toContain('Devis envoyé');
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.status).toBe('quote');
	}}
/>

<Story
	name="EnumArrowPick"
	args={{ ...storyArgs(editDriver(), one('status', 'Statut', '180px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The keyboard-only flow: the highlight starts on the stored value's
		// option, so open + Enter re-commits it (never wipes); the arrow keys
		// move the highlight and it carries the commit.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		let row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.status).toBe('review'); // Bilan pilote — the stored value kept
		// Reopen, navigate two options down (the highlight wraps past the
		// last declared value), and Enter registers the highlighted one.
		await userEvent.dblClick(cell);
		await userEvent.keyboard('{ArrowDown}');
		await userEvent.keyboard('{ArrowDown}');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		expect(cell.textContent).toContain('Besoins identifiés');
		row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.status).toBe('needs');
	}}
/>

<Story
	name="IntegerEdit"
	args={{
		...storyArgs(editDriver(), one('probability', 'Probabilité', '150px', { align: 'right' }))
	}}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		// Type-to-replace: the first char opens the editor with the seed.
		await userEvent.keyboard('150');
		// Above the declared max — the commit blocks, the editor stays open.
		await userEvent.keyboard('{Enter}');
		await sleep(50);
		const editor = cell.querySelector('input')!;
		expect(editor.className).toContain('invalid');
		// Escape cancels — the cell keeps its stored value.
		await userEvent.keyboard('{Escape}');
		await sleep(50);
		expect(cell.textContent).toContain('50');
		// A valid entry commits — the editor reopens on a fresh click (the
		// Escape cleared the selection).
		await userEvent.click(cell);
		await userEvent.keyboard('66');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.probability).toBe(66);
	}}
/>

<Story
	name="DurationEdit"
	args={{ ...storyArgs(editDriver(), one('effort', 'Effort', '170px', { align: 'right' })) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The free-form parser takes `3h 15m`; the committed value is seconds.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('3h 15m');
		// The live hint shows the parsed total while typing.
		expect(cell.textContent).toContain('3h');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.effort).toBe(11700);
	}}
/>

<Story
	name="MoneyEdit"
	args={{
		...storyArgs(editDriver(), one('value', 'CA prévisionnel', '220px', { align: 'right' }))
	}}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens MoneyInput — currency chip + amount. The amount
		// input takes the focus with the stored amount selected, ready for
		// replacement.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		const amount = cell.querySelector<HTMLInputElement>('input.money-amount')!;
		expect(document.activeElement).toBe(amount);
		expect(amount.value).not.toBe('');
		expect(amount.selectionStart).toBe(0);
		expect(amount.selectionEnd).toBe(amount.value.length);
		// Replace the amount; the currency stays USD.
		await userEvent.clear(amount);
		await userEvent.type(amount, '51000');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.value).toEqual({ value: '51000', currency: 'USD' });
	}}
/>

<Story
	name="MoneyTypeReplace"
	args={{
		...storyArgs(editDriver(), one('value', 'CA prévisionnel', '220px', { align: 'right' }))
	}}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The spreadsheet's type-to-replace: the first digit opens the editor
		// with that digit as the amount — the stored value is gone, the rest
		// of the typing lands in the focused input.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('51000');
		const amount = cell.querySelector<HTMLInputElement>('input.money-amount')!;
		expect(document.activeElement).toBe(amount);
		// The display groups through MoneyInput's own formatting.
		expect(amount.value).toBe("51'000");
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.value).toEqual({ value: '51000', currency: 'USD' });
	}}
/>

<Story
	name="DateEdit"
	args={{ ...storyArgs(editDriver(), one('close_date', 'Clôture prévue', '190px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the compact segment field; the year segment
		// holds the focus. Typing fills and auto-advances.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		const year = cell.querySelector<HTMLInputElement>('input.dtp-seg-y')!;
		expect(document.activeElement).toBe(year);
		// The segments hold the stored date, and the keystroke simulation
		// skips full inputs — clear each segment, then type it.
		await userEvent.clear(year);
		await userEvent.type(year, '2028');
		const month = cell.querySelector<HTMLInputElement>('input[aria-label="month"]')!;
		await userEvent.clear(month);
		await userEvent.type(month, '03');
		const day = cell.querySelector<HTMLInputElement>('input[aria-label="day"]')!;
		await userEvent.clear(day);
		await userEvent.type(day, '15');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.close_date).toBe('2028-03-15');
	}}
/>

<Story
	name="PeriodEdit"
	args={{ ...storyArgs(editDriver(), one('sprint', 'Sprint', '260px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the floating two-bound picker (dateperiod —
		// calendar dates, never timezone-converted). The editor frame portals
		// to the document body — a short grid's scroll box would cut it — so
		// the picker lives outside the canvas. The placement is synchronous;
		// wait for the moved frame.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		await waitFor(() =>
			expect(document.querySelector('.cell-editor')?.parentElement).toBe(document.body)
		);
		// The Start bound's year segment holds the focus. The segments hold
		// the stored range — clear each, then type it.
		const inputs = [...document.querySelectorAll<HTMLInputElement>('input.dtp-seg')];
		expect(inputs.length).toBe(6);
		await userEvent.clear(inputs[0]!);
		await userEvent.type(inputs[0]!, '2027');
		await userEvent.clear(inputs[1]!);
		await userEvent.type(inputs[1]!, '02');
		await userEvent.clear(inputs[2]!);
		await userEvent.type(inputs[2]!, '02');
		// The End bound — the picker's own segment inputs, in DOM order.
		await userEvent.clear(inputs[3]!);
		await userEvent.type(inputs[3]!, '2027');
		await userEvent.clear(inputs[4]!);
		await userEvent.type(inputs[4]!, '02');
		await userEvent.clear(inputs[5]!);
		await userEvent.type(inputs[5]!, '28');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.sprint).toEqual({ start: '2027-02-02', end: '2027-02-28' });
	}}
/>

<Story
	name="PeriodTabHops"
	args={{ ...storyArgs(editDriver(), one('sprint', 'Sprint', '260px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Tab inside the pair hops between the bounds — the range is one
		// atomic value, so a Tab from the Start bound must not commit a
		// half-typed edit (the cell would close and the selection would land
		// on the next column). From the End bound — or with Enter — it
		// commits.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		// The editor frame portals to the document body — a short grid's
		// scroll box would cut it. The placement is synchronous; wait for the
		// moved frame.
		await waitFor(() =>
			expect(document.querySelector('.cell-editor')?.parentElement).toBe(document.body)
		);
		const inputs = [...document.querySelectorAll<HTMLInputElement>('input.dtp-seg')];
		expect(document.activeElement).toBe(inputs[0]);
		// Tab from the Start bound lands on the End bound's first segment —
		// no commit, the editor stays open.
		await userEvent.keyboard('{Tab}');
		expect(document.activeElement).toBe(inputs[3]);
		// Shift+Tab walks back to the Start bound.
		await userEvent.keyboard('{Shift>}{Tab}{/Shift}');
		expect(document.activeElement).toBe(inputs[0]);
		// Start → End again, then Enter commits the stored range unchanged.
		await userEvent.keyboard('{Tab}');
		expect(document.activeElement).toBe(inputs[3]);
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.sprint).toEqual({ start: '2026-12-01', end: '2026-12-21' });
	}}
/>

<Story
	name="DatetimeEdit"
	args={{ ...storyArgs(editDriver(), one('due_at', 'Échéance', '220px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the floating datetime frame — five segments plus
		// the buttons never fit one column. The year segment holds the focus.
		// The editor frame portals to the document body — a short grid's
		// scroll box would cut it. The placement is synchronous; wait for the
		// moved frame.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		await waitFor(() =>
			expect(document.querySelector('.cell-editor')?.parentElement).toBe(document.body)
		);
		const year = document.querySelector<HTMLInputElement>('input.dtp-seg-y')!;
		expect(document.activeElement).toBe(year);
		// Wall-clock entry — the segments convert through the display
		// timezone on commit, so the expected UTC form comes from the same
		// conversion (never a hardcoded offset).
		const expected = wallToUtcIso({ y: 2028, m: 3, d: 15, h: 9, mi: 30 }, displayTimezone());
		await userEvent.clear(year);
		await userEvent.type(year, '2028');
		const month = document.querySelector<HTMLInputElement>('input[aria-label="month"]')!;
		await userEvent.clear(month);
		await userEvent.type(month, '03');
		const day = document.querySelector<HTMLInputElement>('input[aria-label="day"]')!;
		await userEvent.clear(day);
		await userEvent.type(day, '15');
		const hour = document.querySelector<HTMLInputElement>('input[aria-label="hour"]')!;
		await userEvent.clear(hour);
		await userEvent.type(hour, '09');
		const minute = document.querySelector<HTMLInputElement>('input[aria-label="minute"]')!;
		await userEvent.clear(minute);
		await userEvent.type(minute, '30');
		// The parsed line shows the stored UTC form the segments commit.
		expect(document.querySelector('.parsed-hint')?.textContent).toContain(expected);
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.due_at).toBe(expected);
	}}
/>

<Story
	name="DatetimePeriodEdit"
	args={{ ...storyArgs(editDriver(), one('term', 'Période', '220px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the floating two-bound picker in datetime mode —
		// ten segment inputs, five per bound, converting through the display
		// timezone on commit. The editor frame portals to the document body —
		// a short grid's scroll box would cut it. The placement is
		// synchronous; wait for the moved frame.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		await waitFor(() =>
			expect(document.querySelector('.cell-editor')?.parentElement).toBe(document.body)
		);
		const inputs = [...document.querySelectorAll<HTMLInputElement>('input.dtp-seg')];
		expect(inputs.length).toBe(10);
		const tz = displayTimezone();
		const startWall: Wall = { y: 2027, m: 2, d: 1, h: 8, mi: 0 };
		const endWall: Wall = { y: 2027, m: 2, d: 28, h: 23, mi: 59 };
		const order = ['2027', '02', '01', '08', '00', '2027', '02', '28', '23', '59'];
		for (let i = 0; i < order.length; i++) {
			await userEvent.clear(inputs[i]!);
			await userEvent.type(inputs[i]!, order[i]!);
		}
		// The committed-text foot shows the parsed pair in the stored form.
		expect(document.querySelector('.pp-committed')?.textContent).toBe(
			`${wallToUtcIso(startWall, tz)} → ${wallToUtcIso(endWall, tz)}`
		);
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.term).toEqual({
			start: wallToUtcIso(startWall, tz),
			end: wallToUtcIso(endWall, tz)
		});
	}}
/>

<Story
	name="ReferenceEdit"
	args={{ ...storyArgs(editDriver(), one('owner', 'Responsable', '220px')) }}
	// A11y backlog (audit 22): the selected chip nests the ✕ button inside
	// the role=button row — the same nested-interactive finding logged on
	// the picker's own stories. Fix the picker structure, then remove this.
	parameters={{ a11y: { test: 'todo' } }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the ReferencePicker — it hydrates the stored
		// record's label through the driver. The chip row takes the focus:
		// Enter opens the search, ✕ clears.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		expect(document.activeElement).toBe(cell.querySelector('.ref-rec'));
		// The picker hydrates the stored record — its chip shows first; the
		// ✕ affordance starts the edit and reveals the search input.
		await userEvent.click(cell.querySelector('button.ref-clear')!);
		const input = cell.querySelector<HTMLInputElement>('input.ref-input')!;
		// Search narrows to one contact; Enter picks it and the focus lands
		// on the chip; a second Enter commits the cell.
		await userEvent.type(input, 'Nina');
		await sleep(500); // the search debounces 220ms
		await userEvent.keyboard('{Enter}'); // pick the record
		await sleep(100);
		await userEvent.keyboard('{Enter}'); // commit the cell
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.owner).toBe('crm.GridContact.2');
	}}
/>

<Story
	name="ReferenceTypeSearch"
	args={{ ...storyArgs(editDriver(), one('owner', 'Responsable', '220px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The spreadsheet's type-to-replace for a reference: the first char
		// opens the editor straight into the record search — the query is the
		// typed char, the menu is open, and the stored token stays in the
		// binding until a pick replaces it.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('nina');
		const input = cell.querySelector<HTMLInputElement>('input.ref-input')!;
		expect(document.activeElement).toBe(input);
		expect(input.value).toBe('nina');
		// The record menu portals to document.body — visible outside the
		// grid's cell box and scroll container (the two-rows clip). The
		// placement is one rAF out; wait for it.
		const menu = within(document.body).getByRole('listbox');
		await waitFor(() => expect(menu).toBeVisible());
		await sleep(500); // the search debounces 220ms
		await userEvent.keyboard('{Enter}'); // pick the highlighted record
		await sleep(100);
		await userEvent.keyboard('{Enter}'); // commit the cell
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.owner).toBe('crm.GridContact.2');
	}}
/>

<Story
	name="ColorEdit"
	args={{ ...storyArgs(editDriver(), one('tint', 'Couleur', '170px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The bare hex input carries a live swatch.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('6e93e0');
		// The swatch previews the parsed colour before the commit (the DOM
		// serializes the hex to its rgb form).
		const swatch = cell.querySelector('.color-swatch')!;
		expect(swatch.getAttribute('style')).toContain('110, 147, 224');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.tint).toBe('#6E93E0');
	}}
/>

<Story
	name="ColorPick"
	args={{ ...storyArgs(editDriver(), one('tint', 'Couleur', '170px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Double-click opens the editor on the stored hex; the picker opens
		// with it. A honeycomb cell writes the bound value, not the textbox.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.dblClick(cell);
		const dialog = within(document.body).getByRole('dialog');
		const picked = within(dialog).getAllByRole('button')[0]!;
		const hex = picked.getAttribute('aria-label')!;
		await userEvent.click(picked);
		// The pick closes the popover and refocuses the hex input. Another
		// cell then takes the press: the outside commit writes the live draft
		// — the picked hex, not the value the textbox held before the pick.
		const other = canvasElement.querySelector('[data-row="1"][data-col="0"]')!;
		other.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0 }));
		await sleep(150);
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.tint).toBe(hex);
	}}
/>

<Story
	name="BooleanFlip"
	args={{ ...storyArgs(editDriver(), one('won', 'Gagné', '130px', { align: 'center' })) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Booleans have no edit mode — the flip is one click, one PATCH.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		const button = cell.querySelector('button.cell-bool')!;
		expect(button.getAttribute('aria-pressed')).toBe('false');
		await userEvent.click(button);
		await sleep(100);
		expect(cell.querySelector('button.cell-bool')!.getAttribute('aria-pressed')).toBe('true');
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.won).toBe(true);
		// A second click flips back — each click is one PATCH.
		await userEvent.click(cell.querySelector('button.cell-bool')!);
		await sleep(100);
		const after = await stored(args.datasource, 'crm.GridDeal.1');
		expect(after.won).toBe(false);
		// The keyboard path: a press on the cell (not the 18px toggle) — the
		// grid's cellMouseDown selects the cell and puts the keyboard focus
		// there. Enter flips (the new key), Space flips back (the historical
		// one) — the two keys are interchangeable. Each flip is one PATCH.
		cell.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
		expect(document.activeElement).toBe(cell);
		await userEvent.keyboard('{Enter}');
		await sleep(150);
		expect(cell.querySelector('button.cell-bool')!.getAttribute('aria-pressed')).toBe('true');
		const entered = await stored(args.datasource, 'crm.GridDeal.1');
		expect(entered.won).toBe(true);
		await userEvent.keyboard(' ');
		await sleep(150);
		expect(cell.querySelector('button.cell-bool')!.getAttribute('aria-pressed')).toBe('false');
		const spaced = await stored(args.datasource, 'crm.GridDeal.1');
		expect(spaced.won).toBe(false);
	}}
/>

<Story
	name="FrozenScrollReturn"
	play={async ({ canvasElement }) => {
		await sleep(400);
		const scroller = canvasElement.querySelector('.grid-scroll') as HTMLElement;
		// Scroll hard right, then press on the last column's cell — the view
		// shows the frozen stack plus the tail columns.
		scroller.scrollLeft = scroller.scrollWidth;
		const cell = canvasElement.querySelector('[data-row="2"][data-col="5"]')!;
		cell.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
		expect(document.activeElement).toBe(cell);
		// Walk left to the first column after the frozen one — the cell that
		// used to stay hidden behind the frozen stack for good (the browser's
		// focus scroll only knows the scroll box, not the sticky overlay).
		for (let i = 0; i < 6; i++) {
			const current = document.activeElement as HTMLElement | null;
			if (Number(current?.getAttribute('data-col') ?? '0') <= 1) break;
			await userEvent.keyboard('{ArrowLeft}');
			await sleep(20);
		}
		const focused = document.activeElement as HTMLElement;
		expect(focused.getAttribute('data-col')).toBe('1');
		// The cell sits clear of the frozen stack: its left edge at or after
		// the frozen column's right edge.
		const frozenRight = canvasElement
			.querySelector('.g-cell.frozen-last')!
			.getBoundingClientRect().right;
		expect(focused.getBoundingClientRect().left).toBeGreaterThanOrEqual(frozenRight - 1);
	}}
>
	{#snippet template()}
		<div style="width: 900px;">
			<Grid {...storyArgs(editDriver(), frozenStrip)} frozen={1} />
		</div>
	{/snippet}
</Story>

<Story
	name="EditError422"
	args={{ ...errorStoryArgs() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// A driver that 422s titles carrying the trigger word.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('boom deal');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		// The cell keeps the typed text under the error frame. The click left
		// the pointer on the cell, so the failure label shows as soon as the
		// refusal lands; it hides the moment the pointer leaves and returns on
		// hover (the raw driver message — the 422 carries no per-field details
		// for the catalogue).
		expect(cell.textContent).toContain('boom deal');
		expect(cell.className).toContain('cell-error');
		// The failure label portals to the document body — a short grid's
		// scroll box would cut it.
		const tip = () => document.querySelector('.error-tip');
		expect(tip()?.textContent).toContain('pris');
		await userEvent.unhover(cell);
		expect(tip()).toBeNull();
		await userEvent.hover(cell);
		expect(tip()?.textContent).toContain('pris');
		await userEvent.unhover(cell);
		expect(tip()).toBeNull();
		// Escape reverts — the typed text drops, the stored value returns,
		// the label goes with the error.
		await userEvent.keyboard('{Escape}');
		await sleep(100);
		expect(cell.className).not.toContain('cell-error');
		expect(tip()).toBeNull();
		expect(cell.textContent).not.toContain('boom deal');
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.title).toBe('Déploiement plateforme qualité Meridian');
	}}
/>

<Story
	name="UndoEdit"
	args={{ ...storyArgs(editDriver(), one('title', 'Opportunité', '300px')) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Commit a retitle, then ⌘Z inverts it through the queue.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('Retitre');
		await userEvent.keyboard('{Enter}');
		await sleep(100);
		expect(cell.textContent).toContain('Retitre');
		await userEvent.keyboard('{Control>}z{/Control}');
		await sleep(100);
		expect(cell.textContent).toContain('Déploiement');
		// The stack: a second ⌘Z is a no-op — the undo write never records
		// itself. ⌘⇧Z re-applies the edit, and ⌘Z inverts it again.
		await userEvent.keyboard('{Control>}z{/Control}');
		await sleep(100);
		expect(cell.textContent).toContain('Déploiement');
		await userEvent.keyboard('{Control>}{Shift>}z{/Shift}{/Control}');
		await sleep(100);
		expect(cell.textContent).toContain('Retitre');
		const redone = await stored(args.datasource, 'crm.GridDeal.1');
		expect(redone.title).toBe('Retitre');
		await userEvent.keyboard('{Control>}z{/Control}');
		await sleep(100);
		expect(cell.textContent).toContain('Déploiement');
		const row = await stored(args.datasource, 'crm.GridDeal.1');
		expect(row.title).toBe('Déploiement plateforme qualité Meridian');
	}}
/>

<Story
	name="PasteTSV"
	args={{ ...storyArgs(editDriver(), pasteColumns) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// Excel → grid: the focused cell receives the native paste event with
		// a TSV payload — CRLF row breaks, a quoted multi-line cell, a
		// thousands-separated amount, and the computed column to skip.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		const tsv = 'Colle A\tpilot\t1250.5\t0\r\n' + '"ligne 1\nligne 2"\tinconnu\t"1,200.00"\t0';
		const event = new Event('paste', { bubbles: true }) as ClipboardEvent;
		Object.defineProperty(event, 'clipboardData', { value: { getData: () => tsv } });
		cell.dispatchEvent(event);
		await sleep(150);
		// The block landed with its top-left at the focused cell, and the
		// selection now covers it.
		expect(cell.textContent).toContain('Colle A');
		const far = canvasElement.querySelector('[data-row="1"][data-col="2"]')!;
		expect(far.getAttribute('aria-selected')).toBe('true');
		// The undeclared enum key failed: the cell keeps its value under the
		// error frame.
		const bad = canvasElement.querySelector('[data-row="1"][data-col="1"]')!;
		expect(bad.className).toContain('cell-error');
		expect(bad.textContent).toContain('Devis');
		// Both rows persisted through the datasource — the money cells kept
		// their row currencies, the computed column stayed read-only.
		const first = await stored(args.datasource, 'crm.GridDeal.1');
		expect(first.title).toBe('Colle A');
		expect(first.status).toBe('pilot');
		expect(first.value).toEqual({ value: '1250.5', currency: 'USD' });
		expect(first.weighted).toBe(65000);
		const second = await stored(args.datasource, 'crm.GridDeal.2');
		expect(second.title).toBe('ligne 1\nligne 2');
		expect(second.status).toBe('quote');
		expect(second.value).toEqual({ value: '1200.00', currency: 'EUR' });
	}}
/>

<Story
	name="PasteErrors"
	args={{ ...storyArgs(editDriver(), pasteColumns) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The toast stack is shared across stories in this browser session.
		for (const t of [...getToasts()]) dismissToast(t.id);
		// A mixed block: row 0 fails its enum and money cells, row 1 lands in
		// full, and the computed column is skipped twice.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		const tsv = 'Titre A\tinconnu\tcent\t0\r\nTitre B\tpilot\t1,200.00\t0';
		const event = new Event('paste', { bubbles: true }) as ClipboardEvent;
		Object.defineProperty(event, 'clipboardData', { value: { getData: () => tsv } });
		cell.dispatchEvent(event);
		await sleep(150);
		// The two bad cells keep their values under the error frame. The
		// failure label shows on hover with the coercion reason — paste marks
		// do not auto-show (the error toast counts them; the frames fade).
		const badEnum = canvasElement.querySelector('[data-row="0"][data-col="1"]')!;
		expect(badEnum.className).toContain('cell-error');
		await userEvent.hover(badEnum);
		// The failure label portals to the document body — a short grid's
		// scroll box would cut it.
		const tip = () => document.querySelector('.error-tip');
		expect(tip()?.textContent).toBe('Pick a value from the list');
		const badMoney = canvasElement.querySelector('[data-row="0"][data-col="2"]')!;
		expect(badMoney.className).toContain('cell-error');
		await userEvent.hover(badMoney);
		expect(tip()?.textContent).toBe('Enter an amount like 1200.50');
		await userEvent.unhover(badEnum);
		await userEvent.unhover(badMoney);
		expect(tip()).toBeNull();
		// The landed row persisted; the failed cells kept their stored values.
		const first = await stored(args.datasource, 'crm.GridDeal.1');
		expect(first.title).toBe('Titre A');
		expect(first.status).toBe('review');
		expect(first.value).toEqual({ value: '130000', currency: 'USD' });
		const second = await stored(args.datasource, 'crm.GridDeal.2');
		expect(second.title).toBe('Titre B');
		expect(second.status).toBe('pilot');
		expect(second.value).toEqual({ value: '1200.00', currency: 'EUR' });
		// One toast per problem kind, with the counts.
		const messages = getToasts().map((t) => t.message);
		expect(messages).toContain('2 read-only cells skipped');
		expect(messages).toContain('2 cells could not be read — marked on the grid');
		expect(getToasts().find((t) => t.message.includes('could not be read'))?.variant).toBe('error');
		for (const t of [...getToasts()]) dismissToast(t.id);
		// A second paste over the same cells clears the stale frames — even
		// when the write is a no-op: the enum cell takes the value the row
		// already holds, row 1 is a full no-op block, and the amounts carry
		// the currency tokens Excel copies in the cell format.
		const repaste = 'Titre A2\treview\t$ 100\t0\r\nTitre B\tpilot\t€ 1,200.00\t0';
		const secondEvent = new Event('paste', { bubbles: true }) as ClipboardEvent;
		Object.defineProperty(secondEvent, 'clipboardData', { value: { getData: () => repaste } });
		cell.dispatchEvent(secondEvent);
		await sleep(150);
		expect(badEnum.className).not.toContain('cell-error');
		expect(badMoney.className).not.toContain('cell-error');
		const repasted = await stored(args.datasource, 'crm.GridDeal.1');
		expect(repasted.title).toBe('Titre A2');
		expect(repasted.status).toBe('review');
		expect(repasted.value).toEqual({ value: '100', currency: 'USD' });
		const repastedSecond = await stored(args.datasource, 'crm.GridDeal.2');
		expect(repastedSecond.status).toBe('pilot');
		expect(repastedSecond.value).toEqual({ value: '1200.00', currency: 'EUR' });
		const secondMessages = getToasts().map((t) => t.message);
		expect(secondMessages).toContain('2 read-only cells skipped');
		expect(secondMessages).not.toContain('2 cells could not be read — marked on the grid');
		// The paste mark's fade: a fresh invalid paste re-marks instantly and
		// holds; after the hold the fading phase eases the frame out. (The
		// final drop is a real-time decay — the full 8s timeline runs in the
		// browser probe; the 10s story budget cannot hold both phases.)
		for (const t of [...getToasts()]) dismissToast(t.id);
		const enumCell = canvasElement.querySelector('[data-row="0"][data-col="1"]')!;
		await userEvent.click(enumCell);
		const fadeTsv = 'inconnu\r\ninconnu';
		const fadeEvent = new Event('paste', { bubbles: true }) as ClipboardEvent;
		Object.defineProperty(fadeEvent, 'clipboardData', { value: { getData: () => fadeTsv } });
		enumCell.dispatchEvent(fadeEvent);
		await sleep(150);
		expect(enumCell.className).toContain('cell-error');
		expect(enumCell.className).not.toContain('cell-fading');
		await sleep(5400);
		expect(enumCell.className).toContain('cell-fading');
		// Clean the shared toast stack for later stories.
		for (const t of [...getToasts()]) dismissToast(t.id);
	}}
/>

<Story
	name="SingularCounts"
	args={{ ...storyArgs(editDriver(), pasteColumns), live: true }}
	play={async ({ canvasElement }) => {
		await sleep(400);
		for (const t of [...getToasts()]) dismissToast(t.id);
		const domain = dealDef.domain;
		const docType = dealDef.doctype;

		// One row created elsewhere — the refresh chip reads singular.
		injectFrame({
			channel: `fanout:${domain}.${docType}:created`,
			event: 'created',
			payload: { id: 'crm.GridDeal.remote-1' },
			headers: { domain, doc_type: docType }
		});
		await waitFor(() => expect(canvasElement.querySelector('.grid-stale')).not.toBeNull());
		expect(canvasElement.querySelector('.grid-stale')?.textContent).toContain(
			'1 new row · Refresh'
		);
		// A second foreign row switches the chip to the plural form.
		injectFrame({
			channel: `fanout:${domain}.${docType}:created`,
			event: 'created',
			payload: { id: 'crm.GridDeal.remote-2' },
			headers: { domain, doc_type: docType }
		});
		await waitFor(() =>
			expect(canvasElement.querySelector('.grid-stale')?.textContent).toContain('2 new rows')
		);

		// One read-only cell skipped by a paste — the toast reads singular.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		const tsv = 'Titre unique\tinconnu\tcent\t0';
		const event = new Event('paste', { bubbles: true }) as ClipboardEvent;
		Object.defineProperty(event, 'clipboardData', { value: { getData: () => tsv } });
		cell.dispatchEvent(event);
		await sleep(150);
		expect(getToasts().map((t) => t.message)).toContain('1 read-only cell skipped');
		for (const t of [...getToasts()]) dismissToast(t.id);
	}}
/>

<Story
	name="PasteUndoRedo"
	args={{ ...storyArgs(editDriver(), pasteColumns) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// One paste = one undo unit: a single ⌘Z reverts both pasted rows
		// whatever order their PATCHes resolved in, and ⌘⇧Z re-applies the
		// whole block.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		const tsv = 'Colle A\tpilot\t1250.5\t0\r\nColle B\tframing\t1,200.00\t0';
		const event = new Event('paste', { bubbles: true }) as ClipboardEvent;
		Object.defineProperty(event, 'clipboardData', { value: { getData: () => tsv } });
		cell.dispatchEvent(event);
		await sleep(150);
		expect(cell.textContent).toContain('Colle A');
		// One ⌘Z — both rows land back on their seed values.
		await userEvent.keyboard('{Control>}z{/Control}');
		await sleep(150);
		const undoneFirst = await stored(args.datasource, 'crm.GridDeal.1');
		expect(undoneFirst.title).toBe('Déploiement plateforme qualité Meridian');
		expect(undoneFirst.status).toBe('review');
		expect(undoneFirst.value).toEqual({ value: '130000', currency: 'USD' });
		const undoneSecond = await stored(args.datasource, 'crm.GridDeal.2');
		expect(undoneSecond.title).toBe('Audit achats Groupe Vallon');
		expect(undoneSecond.status).toBe('quote');
		expect(undoneSecond.value).toEqual({ value: '45000', currency: 'EUR' });
		// ⌘⇧Z re-applies the block — both rows, one press.
		await userEvent.keyboard('{Control>}{Shift>}z{/Shift}{/Control}');
		await sleep(150);
		const redoneFirst = await stored(args.datasource, 'crm.GridDeal.1');
		expect(redoneFirst.title).toBe('Colle A');
		expect(redoneFirst.status).toBe('pilot');
		expect(redoneFirst.value).toEqual({ value: '1250.5', currency: 'USD' });
		const redoneSecond = await stored(args.datasource, 'crm.GridDeal.2');
		expect(redoneSecond.title).toBe('Colle B');
		expect(redoneSecond.status).toBe('framing');
		expect(redoneSecond.value).toEqual({ value: '1200.00', currency: 'EUR' });
		// The redone group is undoable again.
		await userEvent.keyboard('{Control>}z{/Control}');
		await sleep(150);
		const again = await stored(args.datasource, 'crm.GridDeal.1');
		expect(again.title).toBe('Déploiement plateforme qualité Meridian');
	}}
/>

<Story
	name="AllTypes"
	args={{
		...storyArgs(editDriver()),
		selectable: true,
		frozen: 1
	}}
	play={async ({ canvasElement }) => {
		await sleep(400);
		// The manual playground — every editable type in one strip. A smoke
		// check: the fx badge still marks the computed column read-only and
		// the boolean column renders its flip (no editable:false here).
		const headers = [...canvasElement.querySelectorAll('[role="columnheader"]')];
		expect(
			headers.find((h) => h.textContent?.includes('CA pondéré'))?.querySelector('.fx')
		).toBeTruthy();
		expect(canvasElement.querySelector('[data-row="0"] button.cell-bool')).toBeTruthy();
	}}
/>

<Story
	name="NewRow"
	args={{ ...newRowArgs() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		const canvas = within(canvasElement);
		// The ghost create row is always present, dormant (no prompt yet).
		expect(canvasElement.querySelector('.g-new')).toBeTruthy();
		// A click on the ghost row stages the draft with the prompt on the
		// first writable column.
		await userEvent.click(newCell(canvasElement, 0));
		const prompt = canvas.getByText(/New GridDeal — type to create/);
		expect(prompt).toBeTruthy();
		// Type — the editor opens with the seed char (the grid's
		// type-to-replace), Enter commits.
		await userEvent.keyboard('Deal nouvelle ligne');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		// The row landed in the store — under the ghost row, at the top of
		// the buffer (R3: no refetch, so the view sort cannot move it away).
		expect(await rowCount(args.datasource)).toBe(9);
		const bodyRows = canvasElement.querySelectorAll('.g-row:not(.g-head):not(.g-new)');
		expect(bodyRows).toHaveLength(9);
		expect(bodyRows[0].textContent).toContain('Deal nouvelle ligne');
		// The draft closed; the ghost row is back, dormant for the next row.
		const ghost = canvasElement.querySelector('.g-new')!;
		expect(ghost.className).not.toContain('g-new-pending');
		expect(ghost.className).not.toContain('g-new-creating');
		expect(canvas.queryByText(/New GridDeal — type to create/)).toBeNull();
	}}
/>

<Story
	name="NewRowRequiredStage"
	args={{ ...newRowArgs() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		const canvas = within(canvasElement);
		// Excel lets the row exist before it is complete; the create cannot.
		// A commit into a non-required cell stages the draft and holds: one
		// heads-up toast, the required cell carries the inline hint, and no
		// create call goes out. The money column commits with Enter — no
		// portalled picker to drive. The editor hands the focus to the amount
		// input on open; the play targets it directly (the MoneyEdit story's
		// pattern).
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.click(newCell(canvasElement, 2));
		await userEvent.keyboard('1');
		const amountInput = newCell(canvasElement, 2).querySelector<HTMLInputElement>(
			'input.money-amount'
		)!;
		await userEvent.clear(amountInput);
		await userEvent.type(amountInput, '1250.5');
		await userEvent.keyboard('{Enter}');
		await sleep(150);
		// No create yet: the store holds eight documents, the required cell
		// carries the inline hint, and the staged value previews in its own.
		expect(await rowCount(args.datasource)).toBe(8);
		expect(canvas.getByText('Opportunité required')).toBeTruthy();
		expect(newCell(canvasElement, 2).textContent).toContain('1,250.50');
		// The staged line reads red — the document does not exist yet.
		expect(canvasElement.querySelector('.g-new')!.className).toContain('g-new-pending');
		// Naming the required field fires the create — the row lands at the
		// top of the buffer with both staged values, and the ghost row
		// returns to its dormant state.
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('Deal nommée');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		expect(await rowCount(args.datasource)).toBe(9);
		const created = await stored(args.datasource, await createdId(args.datasource, 'Deal nommée'));
		expect(created.title).toBe('Deal nommée');
		expect(created.value).toEqual({ value: '1250.5', currency: 'USD' });
		const bodyRows = canvasElement.querySelectorAll('.g-row:not(.g-head):not(.g-new)');
		expect(bodyRows).toHaveLength(9);
		expect(bodyRows[0].textContent).toContain('Deal nommée');
		// The ghost row is back, dormant.
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-pending');
	}}
/>

<Story
	name="NewRowInvalid"
	args={{ ...newRowArgs(true) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The server refuses the create (unique title). The invalid state
		// holds: the draft stays on the draft row under an error frame with
		// the refusal as its tooltip, and the row count does not move. The
		// tooltip text renders through the validation catalogue (the seam
		// renderer), not the raw backend message.
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('Boom deal');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		expect(await rowCount(args.datasource)).toBe(8);
		const ghostTitle = newCell(canvasElement, 0);
		expect(ghostTitle.className).toContain('cell-error');
		// The click left the pointer on the cell, so the failure label shows
		// with the catalogue text for the details' `unique` code, and hides
		// when the pointer leaves. The label portals to the document body —
		// a short grid's scroll box would cut it.
		const tip = () => document.querySelector('.error-tip');
		expect(tip()?.textContent).toBe('This value is already in use.');
		await userEvent.unhover(ghostTitle);
		expect(tip()).toBeNull();
		await userEvent.hover(ghostTitle);
		expect(tip()?.textContent).toBe('This value is already in use.');
		await userEvent.unhover(ghostTitle);
		expect(ghostTitle.textContent).toContain('Boom deal');
		// The refused line holds the pending red with its error frame.
		expect(canvasElement.querySelector('.g-new')!.className).toContain('g-new-pending');
		// Fixing the value re-attempts on the next commit — the refusal
		// frame drops and the row lands at the top of the buffer.
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('Deal corrigée');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		expect(await rowCount(args.datasource)).toBe(9);
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-pending');
		expect(canvasElement.querySelectorAll('.g-row:not(.g-head):not(.g-new)')).toHaveLength(9);
	}}
/>

<Story
	name="NewRowCancel"
	args={{ ...newRowArgs() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		const canvas = within(canvasElement);
		// Esc is the row-level cancel for the staged values: the draft and
		// the inline hints drop, the prompt returns, and no create went out.
		// The editor hands the focus to the amount input on open; the play
		// targets it directly (the MoneyEdit story's pattern).
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.click(newCell(canvasElement, 2));
		await userEvent.keyboard('1');
		const amountInput = newCell(canvasElement, 2).querySelector<HTMLInputElement>(
			'input.money-amount'
		)!;
		await userEvent.clear(amountInput);
		await userEvent.type(amountInput, '1250.5');
		await userEvent.keyboard('{Enter}');
		await sleep(150);
		expect(canvas.getByText('Opportunité required')).toBeTruthy();
		// The staged line carries the pending red before the cancel.
		expect(canvasElement.querySelector('.g-new')!.className).toContain('g-new-pending');
		await userEvent.keyboard('{Escape}');
		await sleep(100);
		// No create went out, the hint dropped, and the prompt returned.
		expect(await rowCount(args.datasource)).toBe(8);
		expect(canvas.queryByText('Opportunité required')).toBeNull();
		expect(canvas.getByText(/New GridDeal — type to create/)).toBeTruthy();
		// The cancel drops the pending red with the draft values.
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-pending');
	}}
/>

<Story
	name="LaggedSave"
	args={{ ...lagStoryArgs(800) }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The slow link: every write answers after 800 ms. Commit a cell —
		// while the PATCH flies the gutter number yields to the spinner and
		// the cell dims with the optimistic value; the response settles both
		// back to the plain number.
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('Deal lenteur');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		const gutter = gutterOf(canvasElement, 0);
		expect(gutter.querySelector('.gutter-spin')).toBeTruthy();
		expect(cell.className).toContain('saving');
		expect(cell.textContent).toContain('Deal lenteur');
		// The store still holds the old title mid-flight — the lag is real.
		const mid = await stored(args.datasource, 'crm.GridDeal.1');
		expect(mid.title).toBe('Déploiement plateforme qualité Meridian');
		await sleep(900);
		expect(gutter.querySelector('.gutter-spin')).toBeNull();
		expect(gutter.textContent).toContain('1');
		expect(cell.className).not.toContain('saving');
		const done = await stored(args.datasource, 'crm.GridDeal.1');
		expect(done.title).toBe('Deal lenteur');
	}}
/>

<Story
	name="LaggedSaveError"
	args={{ ...lagStoryArgs(800, 'boom') }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The slow link meets a validation refusal. The spinner holds while
		// the PATCH flies; the refusal then turns the gutter danger (the
		// number stays — the row keeps its anchor) with the message as its
		// tooltip, the cell takes the error frame, and the typed value stays
		// (fix-and-retry — never an auto-revert; Esc is the explicit one).
		const cell = canvasElement.querySelector('[data-row="0"][data-col="0"]')!;
		await userEvent.click(cell);
		await userEvent.keyboard('boom deal');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		const gutter = gutterOf(canvasElement, 0);
		expect(gutter.querySelector('.gutter-spin')).toBeTruthy();
		await sleep(900);
		expect(gutter.querySelector('.gutter-spin')).toBeNull();
		expect(gutter.className).toContain('gutter-error');
		// The click left the pointer on the cell, so the label shows as soon
		// as the refusal lands; the message renders through the validation
		// catalogue (the details' `unique` code), and the gutter's native
		// tooltip carries the same text. It hides when the pointer leaves. The
		// label portals to the document body — a short grid's scroll box
		// would cut it.
		const tip = () => document.querySelector('.error-tip');
		expect(tip()?.textContent).toBe('This value is already in use.');
		await userEvent.unhover(cell);
		expect(tip()).toBeNull();
		await userEvent.hover(cell);
		expect(tip()?.textContent).toBe('This value is already in use.');
		await userEvent.unhover(cell);
		expect(tip()).toBeNull();
		expect(gutter.getAttribute('title')).toContain('already in use');
		expect(gutter.textContent).toContain('1');
		expect(cell.className).toContain('cell-error');
		expect(cell.textContent).toContain('boom deal');
		// Fixing the value lands on the next commit — the frame, the label,
		// and the danger gutter drop.
		await userEvent.click(cell);
		await userEvent.keyboard('Deal corrigée');
		await userEvent.keyboard('{Enter}');
		await sleep(1100);
		expect(cell.className).not.toContain('cell-error');
		expect(document.querySelector('.error-tip')).toBeNull();
		expect(gutter.className).not.toContain('gutter-error');
		expect(gutter.getAttribute('title')).toBeNull();
		const done = await stored(args.datasource, 'crm.GridDeal.1');
		expect(done.title).toBe('Deal corrigée');
	}}
/>

<Story
	name="LaggedCreate"
	args={{ ...lagStoryArgs(800, 'boom') }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The create flies slow: clicking the ghost row stages the draft —
		// naming the required field fires the POST, and the `+` gutter
		// carries the spinner while it flies, over the staged line's pending
		// red. A refused create drops the spinner for the danger `+`; the
		// draft stays under the error frame. The fix re-fires the create —
		// slow again, then the row lands at the top and the line closes.
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('boom deal');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		const gutter = canvasElement.querySelector('.g-new .gutter')!;
		expect(gutter.querySelector('.gutter-spin')).toBeTruthy();
		expect(canvasElement.querySelector('.g-new')!.className).toContain('g-new-pending');
		await sleep(900);
		expect(gutter.querySelector('.gutter-spin')).toBeNull();
		expect(gutter.className).toContain('gutter-error');
		expect(newCell(canvasElement, 0).className).toContain('cell-error');
		// The click left the pointer on the cell, so the refusal's label shows
		// as soon as the refusal lands; it hides when the pointer leaves. The
		// label portals to the document body — a short grid's scroll box would
		// cut it.
		const tip = () => document.querySelector('.error-tip');
		expect(tip()?.textContent).toBe('This value is already in use.');
		await userEvent.unhover(newCell(canvasElement, 0));
		expect(tip()).toBeNull();
		await userEvent.hover(newCell(canvasElement, 0));
		expect(tip()?.textContent).toBe('This value is already in use.');
		await userEvent.unhover(newCell(canvasElement, 0));
		expect(await rowCount(args.datasource)).toBe(8);
		// Fixing the value re-fires the create after the lag.
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('Deal lenteur');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		expect(
			canvasElement.querySelector('.g-new .gutter')!.querySelector('.gutter-spin')
		).toBeTruthy();
		await sleep(900);
		expect(await rowCount(args.datasource)).toBe(9);
		// The landed row closed the draft; the ghost row is back, dormant.
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-pending');
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-creating');
	}}
/>

<Story
	name="ChildNewRow"
	args={{ ...childStoryArgs() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		// The toast stack is shared across stories in this browser session.
		for (const t of [...getToasts()]) dismissToast(t.id);
		const canvas = within(canvasElement);
		// The task view config omits the parent column — the grid appends it
		// (a child's listing always shows its owner), so the header row holds
		// title, done, and the appended parent column (the gutter carries no
		// columnheader role).
		const headers = [...canvasElement.querySelectorAll('[role="columnheader"]')];
		expect(headers).toHaveLength(3);
		expect(headers.at(-1)!.textContent).toContain('GridProject');
		// Naming the title holds the create: the composition parent is a
		// required-no-default field the draft still misses (the flat create
		// would answer 422 — the backend routes children through the nested
		// route). The heads-up toast names the parent column.
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('Tâche enfant');
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		expect(await rowCount(args.datasource)).toBe(2);
		expect(canvasElement.querySelector('.g-new')!.className).toContain('g-new-pending');
		expect(canvas.queryByText(/GridProject required/)).toBeTruthy();
		// The parent cell takes the reference editor — the same picker the
		// create form mounts. Enter opens the draft cell's editor (the
		// spreadsheet norm — a click only moves the focus); the editor hands
		// the focus to the picker's search input, whose focus opens the record
		// menu. The menu portals to the document body (the `.ref-menu-rec`
		// class — the picker's hidden type listbox also answers
		// `[role="listbox"]`).
		await userEvent.click(newCell(canvasElement, 2));
		await userEvent.keyboard('{Enter}');
		const list = await waitFor(() => {
			const el = document.querySelector('.ref-menu-rec');
			expect(el).toBeTruthy();
			// The menu portals to the document body — the grid's scroll box
			// would cut the in-flow one (the open flip rides the action's
			// `update`, whose schedule guard once read a stale flag).
			expect(el!.parentElement).toBe(document.body);
			return el!;
		});
		await waitFor(() => expect(list.querySelectorAll('.ref-opt').length).toBe(2));
		// Pick the first project — the pick lands in the picker's binding; the
		// next Enter commits the cell (the wrapper's capture handler).
		await userEvent.click(list.querySelector('.ref-opt')!);
		await sleep(100);
		await userEvent.keyboard('{Enter}');
		await sleep(300);
		// The create fired through the parent's nested route: the row count
		// moved and the created id carries the `{parent}.{rel}.` prefix the
		// nested route mints — the flat route would have refused with 422.
		expect(await rowCount(args.datasource)).toBe(3);
		const newId = await createdId(args.datasource, 'Tâche enfant');
		expect(newId).toMatch(/\.tasks\./);
		const created = await stored(args.datasource, newId);
		expect(created.title).toBe('Tâche enfant');
		// The row landed at the top of the buffer, under the ghost row, with
		// the parent capsule resolving from the stamped meta.parent_id.
		const bodyRows = canvasElement.querySelectorAll('.g-row:not(.g-head):not(.g-new)');
		expect(bodyRows).toHaveLength(3);
		expect(bodyRows[0].textContent).toContain('Tâche enfant');
		await waitFor(() => expect(bodyRows[0].textContent).toContain('Site vitrine'));
		// The draft closed; the ghost row is back, dormant — no prompt and no
		// pending frame (the prompt returns only once the draft re-opens).
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-pending');
		expect(canvasElement.querySelector('.g-new')!.className).not.toContain('g-new-creating');
		for (const t of [...getToasts()]) dismissToast(t.id);
	}}
/>

<Story
	name="ChildNewRowNoRel"
	args={{ ...childStoryArgs() }}
	play={async ({ canvasElement, args }) => {
		await sleep(400);
		for (const t of [...getToasts()]) dismissToast(t.id);
		// A broken composition link: the parent definition declares no
		// `children` entry for this doctype (the `Doctype::Check`
		// `:composition` break). The create refuses before any server call —
		// the form's broken-link message, no doomed round-trip.
		const driver = args.driver as MockDataDriver;
		const raw = driver.getDoctypeDefinition('crm.GridProject');
		if (raw) delete raw['children'];
		await userEvent.click(newCell(canvasElement, 0));
		await userEvent.keyboard('Tâche orpheline');
		await userEvent.keyboard('{Enter}');
		await sleep(150);
		await userEvent.click(newCell(canvasElement, 2));
		// Enter opens the draft cell's editor — the picker's search input
		// takes the focus and its focus opens the record menu.
		await userEvent.keyboard('{Enter}');
		const list = await waitFor(() => {
			const el = document.querySelector('.ref-menu-rec');
			expect(el).toBeTruthy();
			expect(el!.parentElement).toBe(document.body);
			return el!;
		});
		await waitFor(() => expect(list.querySelectorAll('.ref-opt').length).toBe(2));
		await userEvent.click(list.querySelector('.ref-opt')!);
		await sleep(100);
		await userEvent.keyboard('{Enter}');
		await sleep(200);
		// No create went out; the draft holds under the refusal frame and the
		// toast carries the broken-link message.
		expect(await rowCount(args.datasource)).toBe(2);
		expect(canvasElement.querySelector('.g-new')!.className).toContain('g-new-pending');
		expect(newCell(canvasElement, 2).className).toContain('cell-error');
		expect(getToasts().some((t) => t.variant === 'error')).toBe(true);
		for (const t of [...getToasts()]) dismissToast(t.id);
	}}
/>
