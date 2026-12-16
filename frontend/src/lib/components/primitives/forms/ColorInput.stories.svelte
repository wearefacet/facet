<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts" module>
	import { defineMeta } from '@storybook/addon-svelte-csf';
	import { expect, fn, userEvent, waitFor, within } from 'storybook/test';
	import * as m from '$lib/paraglide/messages';
	import ColorInput from './ColorInput.svelte';

	const { Story } = defineMeta({
		title: 'Components/Primitives/Forms/ColorInput',
		component: ColorInput,
		tags: ['autodocs']
	});
</script>

<Story
	name="Default"
	args={{ label: 'Doctype color', placeholder: '#5B8DEF' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByText('Doctype color')).toBeVisible();
		await expect(canvas.getByPlaceholderText('#5B8DEF')).toBeVisible();
	}}
/>

<Story
	name="WithValue"
	args={{ label: 'Invoice tint', value: '#B05E2E' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const input = canvas.getByRole('textbox') as HTMLInputElement;
		await expect(input).toHaveValue('#B05E2E');
	}}
/>

<Story name="Required" args={{ label: 'Theme color', value: '#E4B61A', placeholder: '#RRGGBB' }} />

<Story
	name="InvalidHexFeedback"
	args={{ label: 'Accent', value: '#5B8DEF' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const input = canvas.getByRole('textbox') as HTMLInputElement;
		await expect(input).toHaveValue('#5B8DEF');

		// Focus opens the picker popover; an invalid entry stays uncommitted.
		await userEvent.click(input);
		await userEvent.clear(input);
		await userEvent.type(input, 'zzz');

		// Blur keeps the invalid text in the box (F02-N1) — the error is
		// announced and the host gate holds the save. Escape closes the
		// popover; the message stays at the trigger level.
		await userEvent.tab();
		await userEvent.keyboard('{Escape}');
		await expect(input).toHaveValue('zzz');
		await expect(canvas.getByRole('alert')).toHaveTextContent(m.doc_color_hex_error());

		// A valid entry commits, replaces the text and clears the message.
		await userEvent.click(input);
		await userEvent.clear(input);
		await userEvent.type(input, '3A6B9C');
		await userEvent.keyboard('{Escape}');
		await expect(input).toHaveValue('#3A6B9C');
		await expect(canvas.queryByRole('alert')).toBeNull();
	}}
/>

<Story
	name="Disabled"
	args={{ label: 'Locked', value: '#8A93A2', disabled: true }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		await expect(canvas.getByRole('textbox')).toBeDisabled();
	}}
/>

<Story
	name="StoredAlphaForm"
	args={{ label: 'Legacy tint', value: '#bbbbbbff' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		// The backend stores lowercase `#RRGGBBAA` (`Util::Color`); the editor
		// displays the collapsed uppercase form and commits that back.
		const input = canvas.getByRole('textbox') as HTMLInputElement;
		await expect(input).toHaveValue('#BBBBBB');
		// The popover's paste field takes the wider hex grammar too — an
		// eight-digit paste collapses, a three-digit shorthand expands.
		await userEvent.click(input);
		const dialog = within(document.body).getByRole('dialog');
		const paste = dialog.querySelector('input')!;
		const swatch = canvasElement.querySelector('.color-swatch')!;
		// The paste field arrives pre-filled with the current hex — a paste
		// replaces it.
		await userEvent.clear(paste);
		await userEvent.type(paste, '010101ff');
		await expect(swatch.getAttribute('style')).toContain('rgb(1, 1, 1)');
		await userEvent.clear(paste);
		await userEvent.type(paste, 'abc');
		await expect(swatch.getAttribute('style')).toContain('rgb(170, 187, 204)');
		// Escape closes; the trigger shows the normalized committed form.
		await userEvent.keyboard('{Escape}');
		await expect(input).toHaveValue('#AABBCC');
	}}
/>

<Story
	name="TypedEntryFiresOnchange"
	args={{ label: 'Field color', value: '', onchange: fn() }}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const input = canvas.getByRole('textbox') as HTMLInputElement;
		// A typed hex must publish through `onchange` (the Input contract) —
		// not only through the bindable — or the owner's form bag stays stale
		// and Save sends the old value.
		await userEvent.type(input, '#3366CC');
		await waitFor(() => expect(args.onchange).toHaveBeenLastCalledWith('#3366CC'));
		// The swatch reflects the committed value.
		const swatch = canvasElement.querySelector('.color-swatch')!;
		await expect(swatch.getAttribute('style')).toContain('rgb(51, 102, 204)');
	}}
/>

<!-- F02-N1: the host form gates the save on this widget's parse validity, so
	the flips must reach it — false while the text does not parse, true again
	on a fix, and blank text counts as valid (an abandoned edit). -->
<Story
	name="ReportsValidityFlipsToTheHost"
	args={{
		label: 'Accent',
		value: '#5B8DEF',
		onchange: fn(),
		onvaliditychange: fn()
	}}
	play={async ({ canvasElement, args }) => {
		const canvas = within(canvasElement);
		const input = canvas.getByRole('textbox') as HTMLInputElement;

		// Invalid typing flips the report to false…
		await userEvent.click(input);
		await userEvent.clear(input);
		await userEvent.type(input, 'zzz');
		await waitFor(() => expect(args.onvaliditychange).toHaveBeenLastCalledWith(false));

		// …a fix flips it back…
		await userEvent.clear(input);
		await userEvent.type(input, '3A6B9C');
		await waitFor(() => expect(args.onvaliditychange).toHaveBeenLastCalledWith(true));

		// …and blank text is valid — an abandoned edit, not a failure; the
		// blur restores the committed value so the box never diverges.
		await userEvent.clear(input);
		await waitFor(() => expect(args.onvaliditychange).toHaveBeenLastCalledWith(true));
		await userEvent.tab();
		await expect(input).toHaveValue('#3A6B9C');
	}}
>
	{#snippet template(args)}
		<div style="min-height: 220px; padding: 24px">
			<ColorInput
				label={args.label}
				value={args.value}
				onchange={args.onchange}
				onvaliditychange={args.onvaliditychange}
			/>
		</div>
	{/snippet}
</Story>

<Story
	name="PickReturnsFocus"
	args={{ label: 'Accent', value: '#5B8DEF' }}
	play={async ({ canvasElement }) => {
		const canvas = within(canvasElement);
		const input = canvas.getByRole('textbox') as HTMLInputElement;
		await userEvent.click(input);
		const dialog = within(document.body).getByRole('dialog');
		// Pick a honeycomb cell — the popover closes and the focus returns to
		// the trigger input, so the keyboard flow survives (in the grid the
		// next Enter commits instead of being swallowed).
		const cell = within(dialog).getAllByRole('button')[0]!;
		const hex = cell.getAttribute('aria-label')!;
		await userEvent.click(cell);
		await waitFor(() => expect(document.activeElement).toBe(input));
		await expect(input).toHaveValue(hex);
	}}
/>
