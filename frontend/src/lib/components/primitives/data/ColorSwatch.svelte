<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	/**
	 * A color value, swatch + code. The stored form is `#RRGGBBAA`; an opaque
	 * alpha (`ff`) is dropped from the shown code so the user reads the hue
	 * without the noise — the full value stays in the `title` (UIX-11). A
	 * non-opaque alpha is kept (`#RRGGBB80`), since it changes the colour.
	 */
	let {
		value,
		...rest
	}: {
		/** CSS color value to display (hex, rgb, hsl, etc.). */
		value: string;
	} = $props();

	const shown = $derived(/^#[0-9a-fA-F]{6}[fF]{2}$/.test(value) ? value.slice(0, 7) : value);
</script>

<span class="color-swatch" title={value} {...rest}>
	<span class="color-swatch-chip" style={`background:${value}`}></span>
	<span class="color-swatch-code">{shown}</span>
</span>

<style>
	.color-swatch {
		display: inline-flex;
		align-items: center;
		gap: 6px;
	}

	.color-swatch-chip {
		width: 14px;
		height: 14px;
		border-radius: 3px;
		border: 1px solid var(--border-strong);
		flex: none;
	}

	.color-swatch-code {
		font-family: var(--font-mono);
		font-size: 12px;
		color: var(--text-2);
	}
</style>
