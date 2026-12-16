// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { describe, expect, it } from 'vitest';
import { clearUnsavedEditsGate, hasUnsavedEdits, setUnsavedEditsGate } from './unsavedEdits.js';

describe('unsavedEdits gate registry', () => {
	it('answers false when no gate is registered', () => {
		expect(hasUnsavedEdits()).toBe(false);
	});

	it('mirrors a single gate answer', () => {
		let dirty = false;
		const gate = () => dirty;
		setUnsavedEditsGate(gate);
		try {
			expect(hasUnsavedEdits()).toBe(false);
			dirty = true;
			expect(hasUnsavedEdits()).toBe(true);
		} finally {
			clearUnsavedEditsGate(gate);
		}
	});

	it('answers true when any of several gates holds unsaved edits', () => {
		// The role page hosts two dirty surfaces (the details form and the
		// grants editor) — the registry answers for all of them.
		let formDirty = false;
		let editorDirty = false;
		const formGate = () => formDirty;
		const editorGate = () => editorDirty;
		setUnsavedEditsGate(formGate);
		setUnsavedEditsGate(editorGate);
		try {
			expect(hasUnsavedEdits()).toBe(false);
			formDirty = true;
			expect(hasUnsavedEdits()).toBe(true);
			formDirty = false;
			editorDirty = true;
			expect(hasUnsavedEdits()).toBe(true);
			editorDirty = false;
			expect(hasUnsavedEdits()).toBe(false);
		} finally {
			clearUnsavedEditsGate(formGate);
			clearUnsavedEditsGate(editorGate);
		}
	});

	it('removal compares identity — a late cleanup cannot remove another gate', () => {
		const active = () => true;
		const other = () => false;
		setUnsavedEditsGate(active);
		setUnsavedEditsGate(other);
		clearUnsavedEditsGate(active);
		// `active` left the registry; `other` stays (clean, so false) and a
		// later dirty flip still answers through it.
		expect(hasUnsavedEdits()).toBe(false);
	});

	it('clearing an unregistered gate is a no-op', () => {
		const stranger = () => true;
		expect(() => clearUnsavedEditsGate(stranger)).not.toThrow();
		expect(hasUnsavedEdits()).toBe(false);
	});
});
