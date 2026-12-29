# UnboundChat design system: read this first

**This is a tokens-only design system.** UnboundChat's app is Flutter, so
there are no React components here. `window.UnboundChat` is empty, and you
build with plain HTML/JSX styled **only** by the CSS variables and classes
below. Every value was generated from the shipping Flutter theme. Your design
is a spec that engineers re-implement in Flutter, so do not introduce raw hex
colours, ad-hoc radii, shadows or font sizes that no token expresses.

## Setup

Link `styles.css` once. Put all three attributes on `<html>`: theme and
accent must share one element, or accent colours resolve wrong.

```html
<html data-theme="dark" data-accent="deep-navy" data-platform="android">
<link rel="stylesheet" href="styles.css">
```

- `data-theme`: `light` (default) | `dark`.
- `data-accent`: `deep-navy` (default) | `royal-purple` | `forest` | `teal`
  | `crimson` | `amber` | `cyan` | `magenta`.
- `data-platform`: `android` | `ios` (mobile density) | `macos` | `linux`
  (desktop density) | `windows` (desktop density + tighter corners).

## Token vocabulary (`var(--ub-*)`)

| Family | Names |
|---|---|
| Surfaces | `canvas` < `chrome` < `surface` < `surface-raised` < `surface-interactive` |
| Text | `text-primary`, `text-secondary`, `text-tertiary`, `text-disabled` |
| Borders | `border-subtle`, `border-strong` |
| Accent | `accent`, `accent-hover`, `accent-pressed`, `accent-container`, `accent-container-strong`, `accent-border`, `accent-glow`, `accent-ink` (accent text on surfaces), `on-accent` (text on accent) |
| Status | `warning`, `success`, `danger`, each with a `-container` tint |
| Identity | `provider-openai`, `provider-google`, `provider-router`, `provider-self`; `cost-free`, `cost-budget`, `cost-low`, `cost-mid`, `cost-high`, `cost-premium`, `cost-unknown` |
| Chat | `bubble-top`, `bubble-bottom`, `bubble-border`, `bubble-gradient`, `accent-gradient` |
| Space | `space-xs` 4, `space-s` 8, `space-m` 12, `space-l` 16, `space-xl` 24, `space-xxl` 32 |
| Radius | `radius-xs` 4, `radius-s` 8, `radius-m` 14, `radius-l` 20, `radius-xl` 28, `radius-pill`; platform-aware `radius-control`, `radius-card`, `radius-sheet`, `radius-fab` |
| Density | `app-bar-height`, `content-padding`, `list-tile-padding`, `input-padding` |
| Elevation | `shadow-ambient`, `shadow-floating`, `shadow-accent-glow`; overlays sit on `scrim` |
| Motion | `duration-fast`, `duration-med`, `duration-slow`, `duration-deliberate`, `duration-stagger`, `ease-out`, `ease-in-out`, `ease-spring` (durations become 0 under reduced motion) |
| Fonts | `font-sans` (Inter), `font-serif` (Instrument Serif), `font-mono` (JetBrains Mono) |

**Type classes** (colour stays yours): `.ub-text-screen-title`,
`section-title`, `control-label`, `control-value`, `compact-label`,
`supporting`, `badge`, `mono`, `display-serif`, and the Material scale
`display-*`, `headline-*`, `title-*`, `body-*`, `label-*` (large, medium,
small). **Logo**: `<span class="ub-logo" style="width:48px"></span>`
renders the real mark. Never add a plate or redraw it.

## Where the truth lives

Read `tokens/colors.css`, `tokens/foundations.css` and `tokens/brand.css`
for exact values. Before composing screens, read `guidelines/index.md` and
the guides it links:

- `overview`: IA rules, platforms, accents.
- `layout-and-navigation`, `chat`, `components`: the shipped component
  specs.
- `accessibility-and-motion`.

## Example: a chat turn with the composer

```jsx
<div style={{background:'var(--ub-canvas)', padding:'0 16px'}}>
  <div style={{display:'flex', justifyContent:'flex-end', margin:'4px 0 4px 48px'}}>
    <div style={{background:'var(--ub-bubble-gradient)', border:'1px solid var(--ub-bubble-border)',
      borderRadius:'20px 20px 8px 20px', padding:'12px 14px', color:'var(--ub-text-primary)'}}>
      Summarise this PDF
    </div>
  </div>
  <p style={{fontSize:15, lineHeight:1.55, color:'var(--ub-text-primary)'}}>Here is the summary…</p>
</div>
<div style={{background:'var(--ub-canvas)', borderTop:'1px solid var(--ub-border-subtle)', padding:'8px 10px 12px'}}>
  <div style={{background:'var(--ub-surface)', border:'1px solid var(--ub-border-strong)', borderRadius:'var(--ub-radius-l)'}}>
    <div style={{padding:'12px 14px 4px', fontSize:16, color:'var(--ub-text-disabled)'}}>Message</div>
    <div style={{display:'flex', justifyContent:'flex-end', padding:'0 6px 6px 8px'}}>
      <button style={{width:36, height:36, margin:2, border:0, borderRadius:12,
        background:'var(--ub-accent-gradient)', color:'var(--ub-on-accent)'}}>↑</button>
    </div>
  </div>
</div>
```

# UnboundChat (@unboundchat/claude-design@1.0.0)

This design system is the published @unboundchat/claude-design React library, bundled as a single
browser global. All 0 components are the real upstream code.

## Where things are

- `_ds_bundle.js` — the whole-DS bundle at the project root; loads every component to `window.UnboundChat`. First line is a `/* @ds-bundle: … */` metadata header.
- `styles.css` — the single stylesheet entry: it `@import`s the tokens, fonts, and component styles (`_ds_bundle.css`). Link this one file.
- `components/<group>/<Name>/<Name>.prompt.md` (example JSX + variants), `<Name>.d.ts` (types), `<Name>.html` (variant grid).
- `tokens/*.css` — CSS custom properties, names verbatim from upstream.
- `fonts/` — `@font-face` files + `fonts.css` (when the package ships fonts).
- `guidelines/` — the design system's own usage guidance (5 doc(s), see `guidelines/index.md`). Read these before composing larger layouts.

For a specific component, `read_file("components/<group>/<Name>/<Name>.prompt.md")`.

## Loading

Add these two lines to your page once (React must be on the page first):

```html
<link rel="stylesheet" href="styles.css">
<script src="_ds_bundle.js"></script>
```

Components are then available at `window.UnboundChat.*`. Mount into a dedicated child node (e.g. `<div id="ds-root">`), not the host page's own React root, so the two trees don't collide:

```jsx
const { Component } = window.UnboundChat;
ReactDOM.createRoot(document.getElementById('ds-root')).render(<Component />);
```

## Tokens

78 CSS custom properties from @unboundchat/claude-design. Names are
preserved verbatim from upstream. See `tokens/` for the full list.

- **color** (9): `--ub-surface`, `--ub-surface-raised`, `--ub-surface-interactive`, …
- **spacing** (9): `--ub-space-xs`, `--ub-space-s`, `--ub-space-m`, …
- **typography** (3): `--ub-font-sans`, `--ub-font-serif`, `--ub-font-mono`
- **radius** (10): `--ub-radius-xs`, `--ub-radius-s`, `--ub-radius-m`, …
- **shadow** (3): `--ub-shadow-ambient`, `--ub-shadow-floating`, `--ub-shadow-accent-glow`
- **other** (44): `--ub-logo`, `--ub-canvas`, `--ub-chrome`, …

## Components


