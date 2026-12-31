# Handoff: UnboundChat "Open Rail" redesign

> For the implementing agent. Read this file completely before touching code, then read the numbered docs in order. Everything needed to rebuild every screen, state, animation and easter egg is in this folder.

## 1. Overview

This is a full visual and motion redesign of **UnboundChat**, the privacy-first AI chat app. The Flutter source is this repository. It covers **every screen, sheet and dialog that exists in the app today: 101 surfaces**. No features were added or removed. The information architecture, navigation, capabilities and copy intent all match the shipped app. Only the look, the layout polish and the motion change.

The concept is called **Open Rail**. The UnboundChat logo is a speech-bubble outline ("the rail") that stays **open**, with luminous square **pixels escaping** from the openings. That idea becomes the product's visual and motion language:

| Motif | Where it appears |
|---|---|
| **Open corner**: a surface's 1px border has a gap at the top-right corner, and three small accent pixels float in the gap | Composer card, dialogs, profile card, approval cards, sync hero, Hermes gateway card, upgrade nudge, state cards |
| **Pixel trail**: small accent squares fly along a curve from one element to another | Sending a message (bubble → reply), choosing a model (row → header pill), unlocking (PIN dots → logo) |
| **Pixel burst**: squares explode outward and fade | Toggling tools, favoriting, copying, saving keys, approving an agent action, tips, easter eggs |
| **Rail indicator**: a 3px accent bar that grows from its centre with a spring, then sheds one pixel spark | Selected conversation, active filter, hovered settings row, selected model |
| **Pixel as unit**: squares with 1–3px radius replace dots and circles | Page indicator, PIN dots, progress bars, activity chart, wait indicator, streaming cursor, list markers |
| **Ambient field**: faint accent pixels drift out of the top-right corner | Onboarding, settings pages, empty chat, lock screen |

The open-corner pixels, ambient field and floating logo share one window clock that runs for six seconds after a screen or card appears or returns, the app or window comes forward, the pointer enters the window, a press, scroll or keystroke occurs, or a reply starts or ends. Each occasion extends motion without resetting the picture, with a 900 ms ease-out to rest, all three corner pixels still visible, and a 400 ms ease-in from the same positions on waking.

## 2. About the design files

The files in `prototype/` are **design references built in HTML/React**. They are a working, clickable prototype that shows the intended look and behavior. They are **not production code to port line by line**.

Your task is to **recreate these designs in the existing Flutter codebase**, using its established patterns:
- `lib/core/config/` for tokens: `AppChroma` (`context.chroma.*`), `AppSpacing`, `AppRadius`, `AppMotion`, `AppTypography`, `app_icons.dart`.
- The `Interactive` widget and its `InteractiveStyle` variants for every pressable surface.
- `SettingsScaffold`, `SettingsCard`, `SettingsRow`, `SectionHeader`, `AppCanvas`, `AppSurface`, `showAppSheet` and `showAppDialog`.
- `platformPageRoute` for navigation, and `DesktopSettingsShell` for desktop settings.

Where the prototype introduces something the codebase lacks (open corner, pixel effects, animated logo and so on), build it once as a reusable widget. Recipes are in `docs/06-flutter-recipes.md`. Add any new tokens to the token source in `lib/core/config/` so `claude_design_tokens_test.dart` keeps regenerating `tokens/*.css`.

### How to run the prototype
1. Open `prototype/UnboundChat Prototype.html` in **Chrome or Edge**. Chromium is required for the View Transitions accent reveal; everything else works in any modern browser.
2. The top toolbar controls the preview frame:
   - **Device:** Phone, Foldable (Fold/Unfold), Tablet (Rotate), Desktop, and Half screen, which can be resized by dragging the handle on its right edge.
   - **Platform:** Android, iOS, Windows, macOS or Linux.
   - **Language:** English, Arabic (RTL), Japanese, Thai or Hungarian.
   - **Accent:** all 8 accent swatches.
   - **Theme:** light/dark side by side, a theme toggle, and reduced motion.
3. **Screens** (right drawer) lists all 101 surfaces. Click any entry to jump the frame to it.
4. **Motion** (right drawer) plays each named animation in the live frame.
5. **Eggs** (right drawer) lists the easter eggs with hints and triggers.
6. Everything inside the frame is interactive. Type in the composer and press send, stop, regenerate, copy, swipe rows, long-press the logo, drag sheets down, and so on.

## 3. Fidelity

**High fidelity.** Colors, type, spacing, radii, shadows, motion durations and easings are final. Recreate them precisely. Every value in these docs is either an existing `--ub-*` token, which already maps 1:1 to the Flutter tokens, or is explicitly listed as a **new token** in `docs/01-foundations.md`.

Sample content (conversation titles, model names, prices) is realistic placeholder data from `prototype/proto/data.jsx`. Wire the real data.

## 4. Document index

| File | What's inside |
|---|---|
| `docs/01-foundations.md` | Themes, accents and the full token table. **New tokens to add.** Typography roles, layout classes, breakpoints, z-order, RTL, platform density |
| `docs/02-motion.md` | **Every animation**: trigger, properties, keyframes, duration, easing, stagger, reduced-motion fallback, Flutter mapping |
| `docs/03-components.md` | Every reusable component with exact sizes, colors and states (rest, hover, pressed, focus, on, disabled) |
| `docs/04-screens.md` | All 101 surfaces: layout, content, copy, states and interactions, grouped as in the app |
| `docs/05-easter-eggs.md` | 7 easter eggs: exact triggers, effects, guards |
| `docs/06-flutter-recipes.md` | Dart implementations for the signature pieces: animated logo, open-corner border, pixel burst/trail/rain overlay, ambient pixel field, streaming text, pixel reveal, rail indicator, circular theme reveal, swipe row, CTA shimmer, PIN pad |
| `docs/07-qa-checklist.md` | Acceptance checklist per phase, device matrix, accessibility checks |
| `assets/logo.svg` | The unchanged Open mark from the app |
| `assets/logo-geometry.json` | Rail path, all 24 pixel rects, layer stack and colors for the animated logo |
| `prototype/` | The runnable design reference |

## 5. Prototype file map (source of truth for any value not written in the docs)

| File | Contents |
|---|---|
| `prototype/proto/app.css` | Core styles: buttons, rows, chat, composer, overlays, onboarding, model picker, search, settings, logo keyframes, open corner, rails |
| `prototype/proto/app2.css` | Round 2 styles: sliders, key fields, PIN pad, plans, stats tiles, pixel chart, sync hero, token gallery |
| `prototype/proto/app3.css` | Round 3 styles: option cards, files, diff, gallery, image viewer, memories, personas, Hermes gateway card |
| `prototype/proto/core.jsx` | i18n strings, Icon wrapper (Lucide), **pixel effects** (`burst`, `trail`, `rain`), **animated Logo**, **PixelField**, primitives (`Btn`, `Toggle`, `SRow`, `Card`, `Seg`, `Page`, `Sheet`, `Dialog`, `Menu`) |
| `prototype/proto/data.jsx` | Model catalog, conversations, seeded messages per chat state, suggestions, canned replies |
| `prototype/proto/chat.jsx` | Conversation list, swipe rows, sidebar (full and collapsed), chat header, transcript blocks, message actions, empty chat, composer, voice recording |
| `prototype/proto/screens1.jsx` | Onboarding, model picker (page and dialog), search (page and ⌘K palette), settings hub, desktop settings shell, appearance sheets, add-to-chat, rename |
| `prototype/proto/settings2a.jsx` | Account (auth, email, anonymous, recovery, subscription, devices, upgrade, tip jar), API keys, ChatGPT, self-hosted, helper models, model settings, app lock, lock screen |
| `prototype/proto/settings2b.jsx` | Sync, conflicts, passphrase, backup, restore, stats, budget, logs, token gallery, contact, update, danger dialogs, settings search, web search |
| `prototype/proto/agent3.jsx` | Agent autonomy, agent settings, run history and detail, resources, artifacts, workspace files, recipes, assistant hub, agentic chats |
| `prototype/proto/misc3.jsx` | Hermes, folders, projects, SSH, MCP, Google connector, export, share, tech info, message info, report, revisions, image viewer, gallery, missing attachment |
| `prototype/proto/app.jsx` | App shell: navigation stack, layout switching, overlays host, toasts, **message streaming engine and timing**, easter-egg dispatcher, keyboard shortcuts |
| `prototype/proto/viewer.jsx` | Preview tooling only (device frames, drawers). **Do not implement.** |

## 6. Global rules

1. **Tokens only.** Never hard-code a hex. The only raw colors allowed are the logo's own gradient stops (see `logo-geometry.json`) and OS chrome (macOS traffic lights).
2. **Composite gradients must resolve per theme.** `accentGradient` = vertical `accentHover → accent`. `bubbleGradient` = vertical `bubbleTop → bubbleBottom`. Compute both from the active `AppChroma`, never from a global.
3. **Platform, not width, picks the shell.** Phones on Android/iOS use stacked routes. Foldables (open) and tablets use a split layout with a 320px sidebar. Windows, macOS and Linux use a 280px sidebar, which collapses to a 64px rail below 900px window width or when the user toggles it. See foundations §5.
4. **Reduced motion** (`MediaQuery.disableAnimations`, or the app setting if one exists):
   - All `AppMotion` durations become 0.
   - Pixel effects (burst, trail, rain) are skipped entirely.
   - The ambient field renders one static frame.
   - Infinite loops stop in their end state.
   - Meaning must survive: the wait indicator stays visible, toggles show their end state, and streamed text still appears.
5. **RTL** mirrors everything logical:
   - Rails sit on the start edge.
   - The open corner moves to the top-**left**.
   - The bubble tail corner (8px) moves to bottom-left.
   - Back arrows and chevrons flip.
   - Swipe-to-favorite goes toward the end edge.
   - Page transitions mirror.
6. **Effects never block input.** Every overlay effect ignores pointer events and is interruptible.
7. **Hit targets:** 44px minimum on touch (40px icon buttons; 36px composer tools with a 2px margin). Every icon-only control needs a `Semantics` label, and toggles expose their state.

## 7. Suggested implementation order

1. **Foundations:** new tokens, the corrected composite gradients, `PixelFx` overlay, `OpenCorner` border, `RailIndicator`, `AnimatedUbLogo`, `PixelField`.
2. **Shell:** list and sidebar (full and collapsed), chat header, transcript, composer, streaming.
3. **Core flows:** onboarding, model picker, search (page and palette), settings hub, desktop settings shell.
4. **Settings subtree:** account, keys, sync, backup, stats, logs, security, about, danger zone.
5. **Agent, Hermes, assistant hub, folders, projects, connectors, chat utility sheets.**
6. **Easter eggs and polish:** run the QA checklist on every device class, theme, accent and RTL.


**First-chat model setup** follows the approved no-model composition: the real
72-pixel brand mark, a readable serif title, supporting explanation and the
existing direct model-picker CTA. The mark draws and assembles once, then
rests; reduced motion shows the complete mark immediately. There is no
floating robot badge or arrow to a control elsewhere in the layout. The same
selection action works in phone routes and split/desktop picker dialogs. This
restores the approved pattern and does not add a destination or alter model
selection behavior.

**Subscription status** distinguishes active verification from a settled unknown
result. Only active verification uses progress. An unknown result keeps the
existing subscription destination available, explains sign-in or retry using
the established unavailable-state composition, and omits unverified plan badges.
It never represents missing billing evidence as a confirmed Free or Pro plan.

**Email password recovery** reuses the Email-auth form and settings shell. Only
an exact owned callback permits Save; the unavailable state retains localized
guidance and an exact Close action. Save and Close keep their actual service work
joined before the busy state clears. Identity, session and lock changes clear
widget-local secret fields and fence old outcomes. The normal app-lock, backup
and identity hosts still surround this projection. The existing route stack stays
mounted without input or accessibility exposure. Back from a retained page or
dialog uses the same exact Close operation. Keyboard traversal, control
semantics and reduced-motion meaning are preserved. This documents the existing
Email family and introduces no new destination or template.

**The restored 1.5.170 Home, unified list and engine picker** are recorded in
`docs/04-screens.md` and the Templates page's implemented-runtime records.
Home always uses the existing phone list or split chat/sidebar, with compact
rows and no mode switch. The shared list retains one activity order,
archive/search access and spoken status icons. The 1.5.170 model picker opens
directly, keeps the full model catalog and adds a Hermes filter with agent rows
and small availability labels. Agent selection opens an unsaved composer; first
Send saves its chat and message together. Frozen Candidate 07 templates stay
unchanged.

**Startup recovery** shares
`StartupProblemView` across startup and partition failures. Phones use a
scrolling, start-aligned explanation and bottom actions; widths ≥600 use a
560px open-corner card with the primary action trailing and the code footer
outside. The static logo, reassurance tile and live warning/error notice carry
meaning without motion. Lost keys offer immediate consent-gated Start fresh,
which moves unreadable data aside; one failed retry promotes it. Unknown
failures never offer Start fresh. Slow work has no Retry; after 120 seconds it
instructs close/reopen and offers diagnostic export. The code and installed
version copy together. The diagnostic export mode dialog remains unchanged.

**Pro account gate** keeps plans and prices visible while signed out. The
account note precedes Buy; Buy opens `AccountGateSheet` with anonymous-account
creation and Sign In. The saved plan resumes once after the existing identity
fence and a bounded billing-identity refresh. The signed-in strip, preparing
CTA and warning/retry retain their meaning with reduced motion. Restore uses
the same shell with Sign In and direct recovery; store builds try restoration
first, while desktop web billing has no device purchase to search. This is an
extension of the existing Subscription and authentication family, with no new
Candidate 07 template. The Cloud account-linking card remains blocked pending
its backend ownership result and account membership API.
