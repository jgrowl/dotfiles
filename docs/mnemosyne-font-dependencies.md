# Mnemosyne gallery: font dependencies (input for M1e, Tesserae fonts)

Recorded 2026-12-31 while adding fonts to the dev-podman image. Measured on
the design-system gallery (`crates/web-ui/crates/design-gallery`, dist built
2026-12-31 17:51) and its Playwright suite (`crates/web-ui/browser-tests`),
in disposable read-only containers, no network, `--update-snapshots=none`.
No application code or baseline was changed.

## What the pages ask for

* Gallery: `font: 16px/1.45 system-ui, sans-serif` (`gallery.css`);
  `.form-state` uses `ui-monospace, monospace`; `<code>` uses the UA
  monospace.
* Design system: `--ds-font: inherit` (no family of its own). Weights:
  `.ds-field__label`, `.ds-field__error`, `.ds-disclosure__summary` 600;
  `.ds-tab` 500; `.ds-tab[aria-selected="true"]` 650; `strong`/headings 700.
* No web fonts: every face comes from the system (fontconfig on Linux).

## What the browsers render (Chromium, CSS.getPlatformFontsForNode)

| CSS family / weight           | fonts-noto-core only | + fonts-noto-extra (= host) |
|-------------------------------|----------------------|-----------------------------|
| system-ui, sans-serif 400     | Noto Sans Regular    | Noto Sans Regular           |
| system-ui, sans-serif 500     | Noto Sans Regular    | Noto Sans Medium            |
| system-ui, sans-serif 600     | Noto Sans Bold       | Noto Sans SemiBold          |
| system-ui, sans-serif 650     | Noto Sans Bold       | Noto Sans Bold              |
| system-ui, sans-serif 700     | Noto Sans Bold       | Noto Sans Bold              |
| monospace / ui-monospace 400  | DejaVu Sans Mono     | DejaVu Sans Mono            |
| U+22EF ⋯ (not in Noto Sans)   | DejaVu Sans          | DejaVu Sans                 |

`system-ui` and `sans-serif` resolve through fontconfig's preference order
(Noto Sans before DejaVu Sans when both are installed), not through a name
in the CSS. Firefox follows the same fontconfig result (the probe in
`scripts/tests/dev-podman/fontprobe.py` measures identical widths).

## Screenshot results (Chromium + Firefox, 100 tests)

| Image fonts                                   | Result  | Failing                          |
|-----------------------------------------------|---------|----------------------------------|
| DejaVu only (before)                          | 72/100  | 28 screenshot tests              |
| + fonts-noto-core                             | 96/100  | disclosures 390 px, light/dark   |
| + fonts-noto-core + NotoSans-Medium only      | 96/100  | same 4                           |
| + fonts-noto-core + NotoSans-SemiBold only    | 100/100 |                                  |
| + fonts-noto-extra (image 0e0e4ac7bf36)       | 100/100 |                                  |

The 4 failures were `.ds-disclosure__summary` (weight 600) drawn with
Bold: about 2% of the element's pixels, above `maxDiffPixelRatio: 0.01`.
Tabs (500/650) and the 1280 px views differ too without the extra weights
but stay under the tolerance: latent, not absent.

WebKit: 14 screenshot tests differ on every Debian image; its baselines are
made in the Ubuntu Playwright image (documented in crates/web-ui/README.md).

## For M1e (which fonts Tesserae should provide)

* The presentation currently depends on the viewer's system: Noto Sans with
  its Medium and SemiBold faces (Debian: fonts-noto-core + fonts-noto-extra),
  DejaVu Sans Mono for monospace, DejaVu Sans for U+22EF. Systems without
  Noto (macOS, Windows, many Linux installs) render `system-ui` with other
  fonts and other metrics.
* Candidates to ship as web fonts: Noto Sans 400/500/600/700 (the weights in
  use; 650 rounds to 700 unless a variable font is used), a monospace face,
  and coverage for the symbols in use (⋯ today; the glyph packs have their
  own fonts). A variable Noto Sans (wght axis) would cover 500/600/650
  exactly with one file.
* Screenshot baselines would then stop depending on the host's font
  packages; the Linux browsers would still differ in rasterisation.
