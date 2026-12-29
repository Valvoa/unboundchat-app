# 03 · Components

All sizes are logical px. "Hover" applies only on desktop platforms; touch devices get pressed states only. "Press" scale values are from `pressScale.*` in foundations §3. Unless stated otherwise, colors transition over `fast` (120ms) and transforms over `med` (220ms) with `out` easing.

## 1. Buttons

| Component | Size & shape | Rest | Hover | Pressed | Other states |
|---|---|---|---|---|---|
| **Icon button** | 40×40, radius 12, 20px icon (18 in sheets) | transparent, icon `textSecondary` | `surface` fill + 1px `borderSubtle` inset, icon `textPrimary` | scale 0.92 | focus: 2px `accentBorder` outline, 1px offset |
| **Ghost icon button** | 40×40, radius 12 | transparent, `textSecondary` | `accentContainer`, icon `accentInk` | 0.92 | `.on` = hover look (e.g. collapsed rail New chat) |
| **Composer tool** | 36×36 + 2px margin, radius 12, 18px icon | transparent, `textSecondary` | `surfaceRaised`, `accentInk` | 0.92 | **on**: `accentContainer` + 1px `accentBorder` inset, `accentInk`, icon pulse D14 |
| **Send** | 36×36, radius 12, 18px arrow-up (stroke 2) | `accentGradient`, `onAccent`, 4px `accentContainer` ring | lift −1px, scale 1.03 | 0.95 | **mic** variant: transparent, `textSecondary` (hover `surfaceRaised`/`accentInk`). **stop** variant: `surfaceRaised`, filled 14px square icon, spinning ring D3. **disabled**: `surfaceRaised`, `textDisabled`, no ring. focus: 2px `accent` border |
| **CTA** | min height 48, padding 14×18, radius 14, 15/600, 18px icons, gap 8 | `accentGradient`, `onAccent`, ring 4px `accentContainer` + `shadowAccentGlow` | lift −2, glow 0 16 36 −12 `accentGlow`, shimmer E15 | 0.985 | **secondary**: `surfaceRaised` fill, `textPrimary`, 1px `borderStrong` inset, no ring/shimmer. **disabled**: opacity 0.5 |
| **New chat** | full width, 44 tall, padding 0 16, radius 12, 14/600, 18px plus | `accentContainer`, 1px `accentBorder` inset, `accentInk` | `accentContainerStrong`, lift −1, plus rotates 90° | 0.99 | desktop shows a shortcut badge after the label: `⌘N` / `Ctrl N` in mono 10, 1px `accentBorder`, radius 4, padding 1×5 |
| **Search trigger** | full width, 40 tall, padding 0 12, radius 12, 18px icon, gap 10, 14px `textTertiary` "Search" | `surface` + 1px `borderSubtle` inset | inset becomes `accentBorder`, label `textSecondary` | 0.99 | desktop: shortcut badge `⌘K` / `Ctrl K` pushed to the end (mono 10, `textDisabled`, 1px `borderSubtle`, radius 4) |
| **Message action** | padding 6×8, radius 8, 14px icon, 12px label, gap 6 | transparent, `textSecondary` | `surface`, `accentInk`, lift −1 | 0.94 | active (reading): `accentInk`. Phone form: icon only (label via semantics/tooltip) |
| **Dialog button** | min height 44, padding 0 18, radius 8, 14/600 | **primary** `accentGradient` + `onAccent` · **ghost** transparent `textSecondary` · **danger** vertical gradient danger-mixed-86%-with-textPrimary → `danger`, text `canvas` | ghost: `surfaceRaised`, `textPrimary` | 0.97 | disabled 0.5 |
| **Pill** (filters, chips, choices) | padding 8×12, radius pill, 13/500, 14px icons, gap 6 | `surface` + 1px `borderSubtle` inset, `textSecondary` | `surfaceRaised`, inset `accentBorder`, `accentInk`, lift −1 | 0.96 | **on**: `accentContainer`, inset `accentBorder`, `accentInk`, glow 0 4 14 −6 `accentGlow` |
| **Segmented** | equal-width buttons, gap 6, min height 40, padding 8×12, radius 14 (`radiusM`), 12/500, optional 15px icon | `surface` + `borderSubtle` inset, `textSecondary` | none | 0.96 | **on**: `accentContainer`, `accentInk`, `accentBorder` inset |

## 2. Inputs

| Component | Spec |
|---|---|
| **Dialog / form input** | padding 12, radius 8, `surfaceRaised`, 1px `borderSubtle`, 14px. Focus: border `accent`. Error: border `danger`. Label above in 13px `textTertiary`, gap 6. Placeholder `textDisabled` |
| **Key field** | Row: padding 4 4 4 12, radius 8, `surfaceRaised`, 1px `borderSubtle`, gap 6. Mono 13 input (+0.3 tracking), 40 tall. Trailing icon button toggles eye/eye-off. Focus: border `accent` + 4px `accentContainer` ring. `ok`: border success @55%. `bad`: border `danger` + shake 400ms. `busy`: scan band F1 |
| **Search field** (model picker, search, palette) | 40 tall (44 in the palette), padding 0 12, radius 12, `surface`, 1px `borderSubtle`, 18px search icon in `textTertiary`, gap 8, 14–15px input. Focus: border `accent` + 4px `accentContainer` ring. Clear × appears once there is text |
| **Composer card** | See §5 |
| **Slider row** | padding 14×16, gap 12. Label 13.5/500 (≤40% width). Track 4px radius 2, `accent` up to the value then `surfaceRaised`. Thumb F16. Value badge: mono 12/600 `accentInk` on `accentContainer`, radius 6, padding 2×7 |
| **Switch** | E11. Track off: `surfaceRaised` + 1px `borderSubtle` inset. On: `accentContainer` + 1px `accentBorder` inset. Thumb off `textTertiary`, on `accent`. Focus: 2px `accentBorder` outline, 2px offset |
| **Checkbox row** | padding 14×16, gap 12. Box 20×20 radius 6: 1.5px `borderStrong` inset, or when on `accent` fill + a 14px `onAccent` check (stroke 2.4) that pops in with D3 |
| **Word input (recovery)** | radius 10, `surfaceRaised`, 1px `borderSubtle`. Index mono 10 `textDisabled`, width 16. 40 tall input. Focus: `accent` border. Correct word: success @55% border |
| **Radio card** (languages, initial sync) | padding 12×14, radius 12, `surface` + `borderSubtle` inset. Title 14/600, sub 12 `textTertiary`. Radio 18px circle: 1.5px `borderStrong` inset; selected = 5px inset `accent` ring. Selected card: `accentContainer` + `accentBorder` inset |
| **Option card** (autonomy, export, recipes) | padding 14, radius 14, `surfaceRaised` + `borderSubtle` inset, gap 12. 36px icon tile (radius 10, `surface`, `accentInk`). Title 14/600 with inline tags; description 12.5 `textTertiary`, line-height 1.45. Selected: 1.5px `accent` inset + `accentContainer` |

## 3. Rows and lists

| Component | Spec |
|---|---|
| **Conversation row** | padding 12×16 (dense 9×12), gap 12 (10), 1px `borderSubtle` bottom, square corners. Background `rowBg` (`canvas` on phone, transparent in the sidebar). Hover or selected: `surface`, plus rail B3 (+ spark B4 when selected). Pressed: `surfaceRaised`. **Tile:** 40 (32 dense), radius 10 (9), hue tint (foundations §3), 21px (17) topic icon at stroke 1.7. Tile hover: rotate −5° (spring). Unread: a 10px `accent` dot at top-end (−3, −3) with a 2px `canvas` ring, and the title at 700. **Title:** 14/600 (13) one line ellipsis. **Preview:** 12.5 (11.5) `textTertiary`, 2px below, one line. **Trailing:** column aligned to the top, gap 4: optional 10px filled `warning` star, then mono 11 (10.5) `textDisabled` time. Swipe E7, long press E8 |
| **Filter row** | Optional `FilterRow.trailing` replaces the count; omitted trailing preserves the existing count. Home agent destinations use the same row, active while their chats are shown, with a 16px `AppIcons.add` in `textTertiary` when draft-ready or the existing picker availability label otherwise. Minimum target 44px; hover/rail motion and reduced-motion meaning are unchanged. padding 8×12, radius 8, gap 8, 18px icon, 13/500 `textSecondary`, count at the end in mono 11 `textTertiary`. Hover: `surface`, `textPrimary`, start padding 16. **Active:** `accentContainer`, label `textPrimary`, icon and count `accentInk`, start padding 16, rail inset 6 (B3). Filters, top to bottom: All chats, Favorites, the folders (active folder shows a folder-open icon), Projects (navigates) |
| **Section header** | foundations §4. With an agent filter, Recent reads “Chats with {agent}” and gains a trailing 44×44 `InteractiveStyle.iconGhost` close button with a 16px `AppIcons.close` in `textTertiary`. It returns to All chats. |
| **Settings card** | margin 0 16, `surface`, 1px `borderSubtle`, radius 14, clips its children, 1px `borderSubtle` dividers between rows. No shadow |
| **Settings row** | min height 56, padding 12×16, gap 12. **Tile** 32×32, radius 10, `surfaceRaised`, 1px `borderSubtle`, 16px icon `textSecondary`. **Title** 13.5/500 up to 3 lines with optional inline badge (e.g. PRO tag). **Subtitle** 12 `textTertiary` up to 2 lines. **Value** 12 `textTertiary` ≤50% width, one line ellipsis. **Chevron** 14 `textDisabled`. Toggle rows show a switch instead, and tapping anywhere toggles. Hover E10. Pressed `surfaceInteractive`. Danger rows: title and tile icon `danger`. Disabled: 0.5 |
| **Model row** | padding 12×16, gap 12, aligned to the top, 1px bottom border. **Cost tile** 32, radius 10, background = `cost<Tier>`, provider monogram (mono 700, 34% of the tile size) in `canvas`. Name 14/500. Meta 12 `textTertiary`: "OpenRouter · 200K ctx" (+ " · price pending" for unknown). Tags row: gap 4, 6px above. Trailing: settings icon button (sliders) and star icon button (20px; on = filled `warning` + E13). **Selection shows only as the rail** (B3), never a fill. Hover `surface` |
| **Search result** | padding 12×16, gap 12, 32px tile (radius 9), title 14/600 with `<mark>` highlight (`accentContainerStrong` fill, radius 3, 1px `accent` underline inset), snippet 12.5 `textTertiary` 2 lines with a leading tag ("you" / "reply"), time at the end. Palette: ↑↓ keyboard highlight (`surface`), Enter opens |
| **File row** | padding 10×16, gap 12, bottom border. File glyph 36×40, radius 6/12/6/6 (the top-trailing corner is larger, like a folded page), `surfaceRaised` + `borderSubtle` inset, extension in mono 9/700 `accentInk`. Name 13.5/500 ellipsis, meta 11.5 `textTertiary` |
| **Memory row** | padding 12×16, gap 12, 16px brain icon in `accentInk`. Text 13.5 at 1.5 line-height, meta 11 `textTertiary` with a category tag. Edit and forget icon buttons. Forget: F12 |

## 4. Tags, badges, indicators

| Component | Spec |
|---|---|
| **Capability tag** | padding 1×6, radius 4, mono 10/500, tracking 0.4, line-height 1.5. **neutral**: `surfaceRaised` + `borderSubtle` inset, `textSecondary`. **acc** (vision, reasoning, agent run, learned): `accentContainer`, `accentInk`. **ok** (zdr, free, recommended, SAVE 33%): `successContainer`/`success`. **pro** (PRO, will ask permission, pending count): `warningContainer`/`warning`. **bad** (missing): `dangerContainer`/`danger` |
| **Tier pill** | padding 3×8, radius pill, 10/700, tracking 0.8. PRO: `warningContainer`/`warning`. FREE: `surfaceRaised`/`textTertiary` + `borderSubtle` inset. Hidden on the iOS BYOK build |
| **Provider tile** | Tint mode (sender row, pill, keyflow): size S (22 default), radius 8, background = provider color @18%, monogram (OR / OA / G / SH / H) in the provider color, mono 700 at 40% of S. Cost mode: see Model row |
| **Citation** | inline superscript, min 16×16, padding 0 4, radius 4, `accentContainer`, mono 10/600 `accentInk`, raised 2px |
| **Source chip** | pill, padding 5 10 5 5, `surface` + `borderSubtle` inset, 12px `textSecondary`. Leading 18px circle with the number (`accentContainer`/`accentInk`, mono 10) |
| **Avatar** | 32 (48 in the profile card) circle, `accentContainer` + 1px `accentBorder` inset, initial 13/700 (18) `accentInk` |
| **Sync dot** | F17 |
| **Kbd badge** | mono 10, `textDisabled`, 1px `borderSubtle`, radius 4, padding 1×5 |

## 5. Chat parts

| Part | Spec |
|---|---|
| **Chat key setup strip** (`ChatKeySetupStrip`) | Whole strip is a ≥44px button with one combined message/action semantic label, leading icon and trailing chevron. Message never truncates; action wraps below when needed. `AppSpacing.l` horizontal and `s` vertical padding; theme body-small and label-medium. Tertiary container/ink normally, error container/ink at ≤2 free messages. Shared by free quota and subscription key reminders. |
| **Chat header** | `chrome`, 1px `borderSubtle` bottom, min height 56 (52 desktop), padding 8 12 8 16 (start 8 with back), gap 4. Order: back (phone), **model pill**, spacer, optional **project chip**, search (ghost), more (ghost, vertical ellipsis) |
| **Model pill** | pill, padding 6 10 6 6, `surface` + `borderSubtle` inset, gap 8. 22px provider tile. Label 13/500 "**Model** · Provider" with the provider part in `textTertiary`, ellipsis. 16px chevron-down `textTertiary`. Hover: `surfaceRaised` + `accentBorder` inset. Morph D11. No model: CPU glyph on `surfaceRaised` + "Choose a model" |
| **Project chip** | ≤40% width, padding 5×10, pill, 1px `borderSubtle` inset, 12px `textSecondary`, 13px briefcase. Opens project files |
| **Hermes header** | back, 28px "H" tile, then a title "Hermes · home server" 14/600 over a 11px `success` status line with a pulsing square ("connected · catching up"), a commands ghost button (slash icon), and search |
| **Transcript** | max 760 centred, padding 12 16, bottom padding = composer height + 16 |
| **Day separator** | two 1px `borderSubtle` lines around uppercase 11/500 +0.88 `textTertiary` text, margin 22 0 10 |
| **User message** | aligned to the end, margins 14 0 4 48 (RTL mirrored). **Bubble**: `bubbleGradient`, 1px `bubbleBorder`, radius 20/20/**8**/20, padding 12×14, 15/1.5, pre-wrap, max width min(100%, 720). **Cancelled**: `surface` fill, `borderSubtle`, `textSecondary`, plus a "cancelled" tag. **Attachments above**: file chips (`surfaceRaised`, radius 8, padding 8×10, 20px `accentInk` icon, 13px `textSecondary` name, kind tag). **Meta**: tool tags ("web search", "deep research", "agent") + time. Edit and Copy actions only on the last user message |
| **Assistant message** | no bubble, margin 18 0 6. **Sender row**: 22px provider tile + 12px `textTertiary` model name (+ "stopped" tag), 8px below. **Body**: 15/1.55, blocks separated by 10px. Lists use a 20px marker lane: solid 6px accent squares, outlined nested squares, and 18px numbered plates. Bold 600. Inline code: mono 12.5, padding 1×6, radius 6, `surface`, 1px `borderSubtle` |
| **Code block** | `canvas` fill, 1px `borderSubtle`, radius 14. Header row: bordered language chip mono 11 `textSecondary`, then **wrap** and **copy** buttons (44×44 targets, 16px icons; hover `accentInk`), 1px divider. Body: mono 12.5 at 1.65, padding 12, horizontal scroll, tab 2. Wrap toggles pre-wrap. Copy: D12. Syntax colours use `SyntaxChroma`; closed fences are parsed by `re_highlight` off the build path, while streaming and unknown languages remain plain. Line numbers stay out of selection and copy |
| **Reasoning block** | start padding 16 with a 1px `borderStrong` rail at inset 3 (8px from the top to 6px from the bottom). Header button (padding 4×8, radius 8, pulled −24 so its node sits on the rail): 7×7 accent square node, label, chevron (rotates 90° when open). Steps: 13/1.5 `textSecondary`, each with a 5×5 `textDisabled` square on the rail. Collapse D6 |
| **Sources** | wrap row of source chips, gap 6 |
| **Image** | width min(280, 100%), aspect 7:8, max height 320, radius 14, 1px `borderSubtle`, striped placeholder (135° `surface`/`surfaceRaised` 10px stripes), mono 11 caption. D10 on arrival. Tap opens the full-screen viewer |
| **Agent run card** | `surface`, radius 14, padding 14. Header: "agent run" acc tag + "Claude Sonnet 5 · 4 tools" 12 `textTertiary` + Details action. **Timeline**: items padded 6 0 6 20. Vertical 1px `borderStrong` line at x 5, trimmed to start and end at the first and last node. 7×7 radius-2 node (done `success`, running `accent` pulsing, waiting `warning`). Tool name mono 11.5 `textPrimary`, then the label 13 `textSecondary` |
| **Approval card** | open corner **hot** with `openPx` = `warning` and the border mixed with warning. `surface`, radius 14, padding 14, gap 10. Header: shield-alert icon (`warning`) + mono tool name + "needs your approval". Fields grid (auto / 1fr, gap 6×12): mono 11 `textTertiary` keys (to, subject, body) and 13px values. Actions: **Approve** (primary, check icon), **Deny** (ghost), and at the end an **Autonomy** action. Footnote 11.5 `textTertiary`: "Change one character and it asks again." After a decision the corner closes (plain 1px `borderSubtle` inset) and the header shows "sent" (check-circle, `success`) or "denied" (ban) |
| **Tool activity line** (Hermes) | mono 12 `textTertiary`, 14px globe icon in `accentInk` |
| **Choice pills** (Hermes) | pills. Tapping one sends its text as a user message |
| **Error banner** | persistent, radius 8, padding 12×14, `dangerContainer`, `danger` text, 1px danger @45% inset, 18px alert icon, **Retry** (outlined in currentColor, 32 tall, 12px) |
| **Revision switcher** | mono 11 `textTertiary`: 24×24 chevron buttons around "1/2". Opens Compare revisions |
| **Composer strip** | positioned over the bottom of the chat, `canvas` fill, 1px `borderSubtle` top, padding 8 10 12, inner max 760 |
| **Composer card** | `surface`, radius 20, **open corner** (1px `borderStrong`; focus B2 → `accentBorder`) + gap pixels. Focus shadow 0 12 32 −20 `accentGlow`. **Drop target** (desktop drag): `accentContainer` fill, `accent` border. **Text field**: no fill, padding 12 14 4, 16/1.4, 2px `accent` caret, placeholder "Message" (Hermes: "Message Hermes, or type / for commands"), grows up to 200px. **Tool row**: padding 0 6 6 8 containing attach, web, research, agent, **spacer** (tool note or autonomy chip), then the **send slot** (40×40 holding the send variants). Hermes hides web, research and agent |
| **Attachment tray** | above the card, padding 6 6 10, gap 8, horizontal scroll. Tiles 80×80, radius 12, 1px `borderStrong`, `surface`, 22px icon in `accentInk`, name 10.5 ellipsis. Remove badge: 20px circle at (−7, −7) top-end, `danger` @16% over `canvas`, 12px × in `danger`. Tile in: D15 |
| **Slash command hints** (Hermes) | when the draft starts with "/", pills (padding 5×10, mono 12) float 8px above the card, filtered by prefix; tapping one inserts "cmd " |
| **Empty chat** | centred block ≤420. Greeting (display serif 32) "Good morning / afternoon / evening, *Alex*"; 00:00–04:59 "Still up, *Alex?*" (easter egg). Subtitle 14 `textTertiary` "Your models, your rules. What are we working on?" (night: "The models never sleep either. What is keeping you up?"). 24px below it, a 2-column grid, gap 10, of **suggestion cards**: padding 14, radius 14, `surface`, 1px `borderSubtle`, gap 8, 28px icon tile (radius 8, `surfaceRaised`, `accentInk`), title 13.5/600, description 12 `textTertiary`. Cards: *Summarize a document* / *Review my code* / *Research a topic* (turns on Deep Research) / *Make an image*. A tap fills the composer and focuses it. Background: ambient field B6 with 22 particles |
| **No model** | centred: 72px alive logo, "Pick a model to start" (title large), helper "Choose any model your keys can reach. You can switch mid-chat." (body medium, `textTertiary`), CTA "Choose a model" |

## 6. Shell parts

| Part | Spec |
|---|---|
| **Mobile list header** | padding 14 16 10, gap 8: "UnboundChat" 16/700 −0.16 · spacer · tier pill · 48px logo (intro on the first view; interactive) |
| **Mobile list actions** | padding 0 16 8, gap 8: New chat, then Search |
| **User footer** | `chrome`, 1px top border, padding 10 8 10 16, gap 10: avatar, name 13/600 over "Pro · synced" / "Free · local only" in 11 `textTertiary` with a sync dot, then a settings icon button |
| **Pull easter egg** | overscrolling the list at the top shows the logo sliding in (size = min(40, pull×0.4)) and translates content by pull×0.5 up to 120. It springs back over 320ms |
| **Sidebar (full)** | `chrome`, 1px end border. Header: padding 12 8 10 14, min height 56, 32px logo, title 15/700, tier pill, collapse button (desktop; panel-left-close). Actions padding 0 12 8. Optional **upgrade nudge** (free tier only; open-corner card, margin 0 12 8, padding 12, radius 14, `surface`, sparkles icon in `warning`, "Try Pro free for 30 days" / "Sync, agent, web search, backups"). Scroll: filters (dense) → RECENT → dense rows. User footer |
| **Sidebar (collapsed rail, 64)** | column centred, gap 6, padding 12 0: 32px logo, divider (24×1), New chat (ghost on), Search, divider, first 9 conversation tiles (36px; the selected one gets the rail), spacer, expand button, settings |
| **Page scaffold** | Header `chrome` (atmospheric pages: tint + blur, foundations §3), 1px bottom border, min height 56 (52 desktop), padding 8, gap 4: back icon button, title (screen title role, ellipsis), spacer, actions. Body scrolls, inner max 760, padding 8 0 40 |
| **Atmospheric background** | foundations §3 gradient plus B6 field, behind the header and body |
| **Desktop settings shell** | 240px rail (`chrome`, end border): header (ghost back "Close settings" + "Settings" 16/600), then category filter rows (Account, AI & API keys, Connectors, Chat, Notifications, Appearance, Data, Security & privacy, [Support on iOS], About), a divider, and **Danger zone** in `danger` (active: `dangerContainer` fill, `danger` rail). Pane: the category page (atmospheric, no back button) or a pushed sub-page that navigates within the pane. Choosing a category resets the pane stack |
| **Title bar** (desktop frame) | 34px `chrome`, 1px bottom border, 12px `textTertiary` "UnboundChat". macOS: traffic lights at left 12, centred title. Windows/Linux: 16px logo + title + minimize/maximize/close (46px each) at the end. Native OS chrome in the real app; listed for completeness |

## 7. Overlays

| Part | Spec |
|---|---|
| **Scrim** | `scrim` token, fade 220ms. Menus use a transparent scrim (dismiss on outside tap) |
| **Bottom sheet** | E3. `surface`, 1px `borderStrong` (no bottom border), top radius 28, `shadowFloating`, max width 600 centred. Grab zone 24px with a 36×4 bar (radius 2, `borderStrong`). Header: padding 0 12 8 20, title 17/600 + optional header action. Optional sub: 13 `textTertiary`, line-height 1.45, padding 0 20 8. Body scrolls, padding 4 0 12. Actions row at the end: padding 8 16 16, gap 8, wraps |
| **Dialog** | E4. `surface`, radius 20, `shadowFloating`, **open corner** (rest). Header padding 20 20 8, gap 12: optional 56px icon circle (`accentContainer` + `accentBorder` inset, 26px `accentInk` icon; danger variant uses `dangerContainer`/`danger`), title 17/600, optional sub 14 `textSecondary` 1.5. Body padding 0 20, 14/1.5 `textSecondary`. Actions padding 16 20 20, gap 8, aligned to the end, wraps. On desktop every sheet becomes a dialog (wide = 640). Search palette: wide, top margin 10%, max height 70% |
| **Menu** | E5. Width 220 (240 desktop), padding 6, `surface`, 1px `borderStrong`, radius 14, `shadowFloating`. Anchored to the trigger's end edge (start edge in RTL), clamped 8px inside the window, and flipped above if it would overflow. Items: padding 11×16, radius 8, gap 12, 20px `textSecondary` icons, 14px `textPrimary` label, optional shortcut at the end (mono 10 `textDisabled`). Hover `surfaceRaised`, pressed `surfaceInteractive`. Danger items `danger`. Dividers 1px `borderSubtle`, margin 6×12 |
| **Toast** | E6. Floating at the bottom, centred, max 440, 150px above the bottom on chat screens (48 elsewhere). Padding 14×16, radius 8, gap 10, 20px icon, 14px text, 1px border in the text color @45%, `shadowFloating`. **info**: `surfaceRaised`/`textPrimary`. **ok**: success @14% over `surface`, `success` text. **warn**: warning @14% over `surface`, `warning` text. Optional action button (600, `accentInk`) |
| **State card** | margin 16 16 0, padding 14×16, radius 14, `surface`, **open corner**, gap 12. 40px icon tile (radius 12) in the kind's container and color (acc / ok / warn). Title 14/600, sub 12 `textTertiary`. Optional trailing control |
| **Full-screen image** | `rgb(0 0 0 / 0.92)` backdrop (this OS-media surface is the one allowed raw color). White top bar: close, caption, spacer, zoom, save, share. Image scales in (dialog spring). Double-tap toggles 1× / 2× (220ms out). Tapping the backdrop closes |

### Markdown answers (1.5.166)

`MarkdownAnswerTable` and `MarkdownSourceListMd` implement the approved answer
patterns. H1 is 20/650 with −0.2 tracking; H2 is 16.5/600. H3–H6 are uppercase
mono 10.5 with +0.9 tracking in `textTertiary`. H1 has no automatic rule.
Checkboxes replace list bullets. Quotes use a 3px `accentBorder` rail and a
fading `accentContainer` fill. Links use `accentInk` and a 1px `accentBorder`
underline. Inline code uses a bordered `surface` chip with radius 6.

Markdown tables have a clipped radius-14 `surface` card, a `surfaceRaised`
header with uppercase mono 10.5 labels, 13.5px rows and horizontal hairlines.
The first column is semibold; mostly numeric columns align right with tabular
figures. Wide cards scroll with edge fades. The footer reuses localized row
counts, Expand and Copy; CSV escaping preserves all rows. Expand reuses the
shared sheet/dialog transport with a full-height reading area.

Code headers have a bordered language chip and optional filename. Copy and
wrap retain 44px accessible hit areas. Unlabelled tool snippets retain compact
controls. Bodies use mono 12.5/1.65 with an unselectable number gutter.
`SyntaxChroma` derives keyword, string, number, comment, function and type/error
inks from the current theme. The bounded highlight cache uses exact code and
canonical language keys, independent of theme. Parsing receives raw text;
`Utf16Sanitizer.prepareForTextLayout` is applied only to visible spans.

Sources appear once as bordered pills with an 18px numbered circle and domain.
Full titles remain in semantics. Stored sources already linked in the answer
and redundant link-explorer controls are omitted.

## Answer visuals

Assistant answer text uses the generated UI block registry. The per-type catalogs
in `lib/features/chat/domain/ui_blocks/types/` own schemas, limits and model
guidance. All cards use `UiBlockShell`: `surface`, `borderSubtle`, radius 14, a
14px semibold header that ellipsizes, an optional uppercase mono kicker at the
content edge and 12×14px content insets. Body and figures use the existing
semantic typography roles.
Chart series use accent first, then existing semantic/provider chroma colors;
labels and a spoken data summary keep color from carrying meaning alone.

Pending fences show a static 160px minimum placeholder, including with reduced
motion. Unavailable blocks retain their raw source in the normal code component
and a localized hint. Choices and forms are disabled outside the newest finished
assistant answer, while a turn runs, or while turn status is unknown. Local sort,
step checks and calculator controls remain usable in history. Sends leave the
composer draft, attachments and reply target alone.

Controls have at least 44px targets, native keyboard focus and semantic labels.
Charts support pointer values and left/right keyboard inspection. Tables scroll
horizontally when needed, otherwise fill the frame, and bound long lists
vertically.
Charts have no inner plot border except a keyboard focus ring; legends sit
`AppSpacing.s` below the plot and x labels center under their groups or points.
Compare uses adjacent canvas cards, tag pills, optional serif prices and
checked highlights. Cards scroll horizontally on narrow screens and fit side
by side on wide screens. The first explicit pick wins, else the first badge;
only that card has an accent border and bounded ring. Pros/cons start collapsed
under Details and restore through the shared saved UI block state. All v1
fields still parse. Native tables keep sorting and scrolling while matching
MarkdownAnswerTable's raised mono header, semibold first column, numeric
figures and quiet row rules. Stats use two columns below 520px and up to four above,
ordered label, value, note. Step detail is muted supporting copy; meta is caption.
Form sliders and calculator inputs trim trailing zeros, use whole numbers for
integral ranges, and otherwise follow step precision up to four decimal places.
Text and form errors wrap at large text sizes. No animation is required
to understand any state. The fixtures are representative data, not live claims.

### Info and decision blocks (1.5.166)

`callout`, `facts`, `proscons`, `scorecard` and `timeline`. Callouts use radius
12, semantic background/border overrides and a 22px icon tile. Tip uses accent,
warning uses warning, important uses danger, success uses success, and note uses
the neutral surface. The note body is inline-only Markdown; links are real text
spans opened by the existing message-link opener, and images never load. Facts
use uppercase mono keys and primary values, with two columns when room permits.
Pros/cons use success/danger tints and stack when long text needs room.
Scorecards use a 40px serif number, a named scale, a source/basis caption and
criterion bars on that same scale. Dated timelines preserve source order with
wrapping date labels, square marks and a vertical rail. Catalog guidance
requires supplied or sourced facts and forbids made-up ratings and prices.

### Task, question and media blocks (1.5.166)

`checklist`, `faq`, `tabs`, `recipe`, `event`, `links` and `gallery`.
Checklist headers show done / total and a 6px success progress bar. Named groups
have mono section labels; checks stay readable with a strike-through. FAQ has
one-tap answer toggles and starts with the first answer open. Tabs use wrapping
pills; selected pills use accentContainer and accentInk. Inline answers support
Markdown links and emphasis without rendering images or block constructs.

Recipe headers use a 44px-target servings stepper. Ingredient amounts scale from
the immutable source; fractions use quarter glyphs and rounded counts show ~.
Events retain their source local date in a month/serif-day tile and display their
explicit offset. Add to calendar writes RFC 5545 to private account/Guest cache
and uses the existing file-share adapter. It creates no remote event by itself.
Link rows use a 64×48 thumbnail or a domain-letter tile; their mono domain is
derived from the real destination. Gallery uses a 2:1 lead tile and two side
slots with a +N count. The complete image list stays reachable with paging.

Remote media never loads automatically. A tile opens the same tap-to-load
consent, placeholder and retry UI as Markdown. Decoded gallery images open the
E8 viewer with existing Save/Share actions. Loaded link thumbnails open their
real source URL. Decoded thumbnails remain until this block is disposed. Missing
images use token-coloured placeholders. Checklist checks, FAQ expansion,
selected tabs and servings use the existing message/block private draft writer.
Text copies use saved source defaults. All controls retain keyboard focus and at
least 44px targets; pills wrap and text grows with scaling. No custom motion is
needed for these blocks.

### Travel answers (1.5.166)

`place`, `places`, `dayplan` and `weather`. Place cards show only supplied facts.
Numbered place rows keep details inline and save expansion through the existing
private block-state mechanism. Action buttons are compact (13px labels, 16px
icons) with at least 44px hit areas; Route is the filled primary.
`maps_launch.dart` opens Android/iOS native maps with a web fallback; desktop
uses browser maps. No device location is read. Photos use the same
`AssistantRemoteImage` consent, guarded loader, and retry state as Markdown.
The readable consent area grows with text scaling; absent images keep the
compact neutral gradient from the approved mockup.

Day plans use a vertical rail, square stop markers, dashed travel pills and an
inline Map text link in the stop's detail line. Weather uses sourced forecasts
only, bundled condition icons, a serif temperature, a horizontally scrolling
hourly strip, and daily bars sharing the entire week's temperature range.
Unknown facts stay absent. The fixtures do not claim live hours, ratings, phone
numbers, prices or forecasts.

### News and media (1.5.168)

`news`, `quote` and `score` use `UiBlockShell`. A news item's mono kicker row
reads urgency chip, region, topic and localized date separated by muted ` · `;
breaking uses the danger tone with a siren icon, update the accent with a refresh
icon. The title leads, followed by the summary, accent-marker points, a muted
"Not yet confirmed" inset and the same numbered source pills as Markdown
answers. Quotes sit beside an accent rail with a serif quotation mark at the first
line; the name is semibold and role, source and date are muted caption text.
Scoreboards show serif scores, a live/final/scheduled pill and an events list
with minute, side alignment and kind icons. Facts come from sources only.

### Travel paperwork (1.5.168)

`booking`, `flight` and `contact` reuse `UiBlockShell`, the neutral place-card
pills, icon tiles and compact action faces with padded 44px targets. Bookings
show a kind tile, a trailing status, human source-local dates and a mono code chip
with the standard clipboard feedback. Flight legs use large mono IATA codes,
a thin route, local clocks, compact differing UTC offsets and warning actual
times beside struck scheduled times. Terminal/gate and seat/belt stay inline.
Contacts use local initials, compact tappable rows, long-press copy and one
wrapping bottom action group. Map and Call reuse `maps_launch.dart`; Open, Email
and WhatsApp use the message link opener. Unknown fields stay absent.

### Data and status (1.5.168)

`ticker` shows a big serif price with locale grouping, a change line whose arrow
and sign carry the meaning (not colour alone), a sparkline in the change tone and
compact single-line stats; "as of" times read naturally. `progress` lists items
with status-shaped icons (check, ring, x, circle, slash), the time beside the
title and a visible word only for failures. `tree` uses 32px rows with 44px hit
targets, indent guides and saved expansion; `mono` trees show folder/file icons.

### Live state (1.5.168)

Day plans, timelines and events read the current time when they describe today:
done items dim and their markers hollow, the current stop shows a "Now" pill and
a soft halo, the next shows "Next · in N min" (minute ticks, paused in the
background), timelines mark Today/Next, and events show "in 2 h", "Now" or
"Ended". Pills sit in the title row. Plans without a date use the message time
only when an item is still ahead. Other days render unchanged.

New types are generation 3 (`introducedIn: 3`): the relay lists them only for
gateways whose connected apps all advertise `ui_blocks_v3`.

### Setup action cards and inline failures

`OptionCard.trailing` marks an action card: center the row and place the trailing
widget after `AppSpacing.s`. Navigation cards use an 18 px `chevronRight` in a
24 px box with `textTertiary`. They have button semantics and no selected state.
On first-run navigation the chosen card shows `PixelHopIndicator(scale: .5)`
and `accentBorder`; the other actions disable at 55% opacity. The busy card
announces `loading` and is disabled. Keyboard focus retains its 2 px accent ring.
Reduced motion shows the indicator's static frame. Selectable cards keep their
existing appearance and have no trailing widget.

The start page opens a path on one tap and has no primary footer CTA. Existing
servers open Pair your agent directly. That screen adds the agent prerequisite
and the quiet external Step-by-step guide only in manual-command states.

BYOC primary-action errors sit directly above that action, with `AppSpacing.l`
above and `AppSpacing.m` below the live-region callout. Reveal new errors with
`Scrollable.ensureVisible` and accessible motion; retain action focus. Bootstrap
failures show a static failed progress row, the stage title and reason, a delete
and retry/resize primary action, then Send report and the existing server details.
Deletion returns to a fresh price confirmation; it never repeats paid creation.
