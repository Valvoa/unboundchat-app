# 01 · Foundations

All `--ub-*` names map 1:1 to the Flutter token classes. `--ub-text-primary` becomes `context.chroma.textPrimary`, `--ub-radius-m` becomes `AppRadius.m`, and so on. For exact hex per theme and accent, see `prototype/_ds/unboundchat-*/tokens/colors.css`, which is generated from your own `lib/core/config/`.

## 1. Themes and accents

- **Themes:** light and dark, both first-class. Every screen was designed and checked in both.
- **Accents:** `deep-navy` (default), `royal-purple`, `forest`, `teal`, `crimson`, `amber`, `cyan`, `magenta`. Only accent-derived tokens change: `accent`, `accentHover`, `accentPressed`, `accentContainer`, `accentContainerStrong`, `accentBorder`, `accentGlow`, `accentInk`, `onAccent`, `bubbleTop`, `bubbleBottom`, `bubbleBorder`, `shadowAccentGlow`.
- **Contrast rule:** accent-colored *text* on surfaces always uses `accentInk`, never `accent`. Text *on* an accent fill uses `onAccent`.

### Composite gradients (a bug in the web tokens; get it right in Flutter)
```
accentGradient = LinearGradient(begin: top, end: bottom, colors: [chroma.accentHover, chroma.accent])
bubbleGradient = LinearGradient(begin: top, end: bottom, colors: [chroma.bubbleTop, chroma.bubbleBottom])
```
Both must be computed from the **active** chroma, so light/dark and every accent update them.

## 2. Existing tokens used (reference)

| Family | Tokens |
|---|---|
| Surfaces | `canvas` < `chrome` < `surface` < `surfaceRaised` < `surfaceInteractive` |
| Text | `textPrimary`, `textSecondary`, `textTertiary`, `textDisabled` |
| Borders | `borderSubtle`, `borderStrong` |
| Status | `warning`, `success`, `danger`, each with a `*Container` |
| Identity | `providerOpenai`, `providerGoogle`, `providerRouter`, `providerSelf`; `costFree`, `costBudget`, `costLow`, `costMid`, `costHigh`, `costPremium`, `costUnknown` |
| Space | xs 4, s 8, m 12, l 16, xl 24, xxl 32 |
| Radius | xs 4, s 8, m 14, l 20, xl 28, pill 999; platform: control 8/6(win), card 12/10, sheet 16/12, fab 16/12 |
| Elevation | `shadowAmbient`, `shadowFloating`, `shadowAccentGlow`, `scrim` |
| Motion | fast 120, med 220, slow 320, deliberate 480, stagger 24ms/item. `easeOut` (0.2,0.7,0.2,1), `easeInOut` (0.4,0,0.2,1), `easeSpring` (0.34,1.56,0.64,1) |
| Fonts | Inter (sans), Instrument Serif (serif), JetBrains Mono (mono) |

## 3. NEW tokens introduced by this redesign (add to `lib/core/config/`)

| Token | Value | Used by |
|---|---|---|
| `openCorner.gapRest` | 22 | Size of the square cut from the top-trailing corner of an open-corner border |
| `openCorner.gapFocus` | 30 | Gap when the surface is focused or "hot" (composer focused, pending approval) |
| `openCorner.pixels` | 3 squares: 5×5 at (left 1, bottom 5); 4×4 at (45%, 35%); 3×3 at (right 2, top 1), all inside the gap box; radius 1; color `accent` (or overridden, e.g. `warning` on approvals); opacity .7 rest (.5 for the 3px one), 1.0 focused | Open corner |
| `openCorner.border` | rest `borderStrong`, focused `accentBorder` | Open corner |
| `atmosphere.alpha` | dark 0.09, light 0.055 (unchanged) | Atmospheric canvas |
| `atmosphere.center` | (82%, −6%) of the box, radius = farthest corner | Atmospheric canvas |
| `atmosphere.stops` | accent@alpha 0% → `chrome` 52% → `canvas` 100% | Atmospheric canvas |
| `atmosphere.headerTint` | `chrome` at 72% opacity + backdrop blur σ 16 | Page headers on atmospheric pages |
| `pixel.radius` | 1 (≤5px squares), 2 (6–10px), 3 (PIN dots 14px) | All pixel motifs |
| `pixel.minSize` / `pixel.maxSize` | 2 / 5 (bursts), 2 / 6 (trails), 3 / 8 (rain) | Pixel FX |
| `tile.hueTint` | fg = `oklch(0.68 0.13 H)`; bg = fg @ 14% over transparent; border = fg @ 30% | Conversation tiles, folder tiles. H per conversation or folder, see §7 |
| `rail.width` / `rail.inset` | 3 / 8 top and bottom (6 on filter rows) | Rail indicator |
| `rail.spark` | 3×3 accent square travelling (+12, −10) while fading, 800ms easeOut, 120ms delay | Rail indicator |
| `ring.send` | 4px spread `accentContainer` | Send button, CTA |
| `ring.focus` | 4px spread `accentContainer` + 1px `accent` border | Search fields, key fields |
| `pressScale.*` | icon .92, tool .92, send .95, cta .985, newChat .99, action .94, dialogBtn .97, pinKey .90, row .99 | `Interactive` |
| `cursor` | 8×16, radius 1, `accent`, blink 1s at 2 steps (opacity 1 → .35) | Streaming |

## 4. Typography roles

Colors are set at the call site; default is `textPrimary` unless noted.

| Role | Family | Size / weight / line-height / tracking | Where |
|---|---|---|---|
| Hero (onboarding) | Instrument Serif | clamp(40, 11% of container width, 64) / 400 / 1.0 / −0.6 | Onboarding headlines. The accent phrase is *italic* in `accentInk` |
| Display serif | Instrument Serif | 32 / 400 / 1.1 / −0.32 | Empty-chat greeting (name in *italic* `accentInk`), auth hero, stub titles 30 |
| Pro headline | Instrument Serif | 30 (40 on the subscription hero) / 400 / 1.05 / −0.3 | Upgrade, subscription |
| Pro price | Instrument Serif | 40 / 400 / 1.0 | Plan cards, budget sheet |
| Stat number | Instrument Serif | 34 / 400 / 1.0 / −0.4, tabular figures | Stats tiles |
| Tip amount | Instrument Serif | 32 / 400 | Tip jar |
| Screen title | Inter | 20 mobile, 18 desktop / 600 / 1.25 / −0.2 | Page headers |
| List header title | Inter | 16 / 700 / −0.16 | "UnboundChat" on the mobile list; 15/700 in the sidebar |
| Sheet and dialog title | Inter | 17 / 600 / −0.17 | Overlays |
| Kicker | JetBrains Mono | 11 / 400 / uppercase / +0.9, `accentInk`, prefixed by a 6×6 accent pixel | Onboarding step "01 / 04", subscription, upgrade |
| Section header | JetBrains Mono | 10 / 700 / uppercase / +0.88, `textTertiary`, padding 18 16 8 | All section headers |
| Body (chat) | Inter | 15 / 400 / 1.55 | Assistant markdown, user bubble (1.5) |
| Composer input | Inter | 16 / 1.4 | Composer |
| Row title | Inter | 14 (13 dense) / 600 read, 700 unread / 1.3 | Conversation rows |
| Settings title | Inter | 13.5 / 500, wraps up to 3 lines | Settings rows |
| Supporting | Inter | 12 / 1.4, `textTertiary` | Subtitles, notes (notes use line-height 1.5) |
| Meta and mono | JetBrains Mono | 10–12 | Times (11), tags (10/500/+0.4), keys (13), code (12.5/1.6) |
| Big code | JetBrains Mono | 30 / tracking 6, each char staggers in | Device codes (ChatGPT, Hermes pairing) |

## 5. Layout classes

| Form | Shell | Details |
|---|---|---|
| **Phone** (Android/iOS, any foldable when folded) | Stacked routes | List → push chat. Every settings page and every non-desktop sheet is a full route or a bottom sheet |
| **Foldable open** (e.g. 884×1104) and **tablet** (1180×820 / 820×1180) | Split | Sidebar **320px**, then chat. Settings opens the desktop settings shell (240px rail, then pane). Sheets stay bottom sheets on Android/iOS |
| **Desktop** (Windows/macOS/Linux) | Split | Sidebar **280px**. It collapses to a **64px** icon rail automatically when the window is under 900px wide, or manually via the collapse button. Sheets render as centered dialogs (420px, or 640px when scrollable or wide). Search opens as the ⌘K / Ctrl K palette dialog. The model picker opens as a 640×680 dialog |
| **Desktop half screen** (720×900) | Split, auto-collapsed rail | Same as desktop |

- **Content width caps:** transcript and composer 760, settings pane 760, onboarding content column 440, empty-chat block 420, gallery 960.
- **Sheet:** max width 600, max height = container − 40, top corners `radiusXl`. Dialog: max 420 (640 when wide), max height = container − 48, radius `radiusL`.
- **Onboarding** switches to two columns (art on the start side, copy on the end side, gap 56) when **its container is ≥ 760px wide**, and hides the small top logo.
- **Message action labels:** icon only on the phone form, icon + label on all other forms.
- **Unfold/fold live:** changing the form keeps the current chat. Phone → split puts the open chat in the main pane. Split → phone rebuilds the stack as [list, chat].

### System bars (drawn by the OS; listed for background matching)
- The status bar background follows the top screen: the list and onboarding use `canvas`; everything else uses `chrome`. The home indicator area uses `canvas` on chat and `chrome` on the list.

## 6. Z-order (bottom → top)
Route content → composer (z 4 inside chat) → chat header (z 4) → overlays (sheets, dialogs, menus, z 50) → image viewer (z 55) → toasts (z 70) → **pixel FX layer (z 95, ignores pointers)**.

## 7. Conversation and folder hues (H for `tile.hueTint`)
- **Conversations** (by topic icon): math 262, agent 150, docs 210, code 30, web 190, Hermes 40, image 320, translate 0, thesis 280, food 20, bike 110, mail 210, sleep 250, tax 60, garden 130, poem 340, reno 40, space 300, wine 350, new chat 262.
- **Folders** (user-pickable, 8 swatches): 262, 150, 30, 0, 320, 200, 60, 110.
- In production, derive H deterministically, e.g. `hash(conversationId) % 360`, or pick from these eight so tiles stay harmonious.

## 8. RTL specifics
- **Logical edges:** use `EdgeInsetsDirectional` and `AlignmentDirectional` everywhere.
- **Open corner:** the gap and its pixels move to the top-start corner, and the pixel group is mirrored horizontally.
- **Bubble tail:** the user bubble becomes 20/20/20/**8** (bottom-left) instead of bottom-right. The user message margin becomes 48px on the right.
- **Icon mirroring:** mirror `arrow-left`, chevrons, `arrow-right` in CTAs, the sidebar panel icons, and the reasoning chevron.
- **Swipe rows:** direction is logical. Swiping toward the end edge favorites; swiping toward the start edge deletes.
- **Menus:** anchor to the start edge of the trigger instead of the end edge.
