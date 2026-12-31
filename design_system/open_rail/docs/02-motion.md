# 02 · Motion specification

Easing names:
- **out** = `--ub-ease-out` cubic (0.2, 0.7, 0.2, 1)
- **inOut** = (0.4, 0, 0.2, 1)
- **spring** = (0.34, 1.56, 0.64, 1), which overshoots
- **fx** = (0.2, 0.7, 0.2, 1) for particles
- **trail** = (0.4, 0, 0.2, 1)

Durations use the `AppMotion` tokens where they exist. Anything else is listed as a literal.

The open-corner pixels, ambient field and floating logo share one window clock that runs for six seconds after a screen or card appears or returns, the app or window comes forward, the pointer enters the window, a press, scroll or keystroke occurs, or a reply starts or ends. Each occasion extends motion without resetting the picture, with a 900 ms ease-out to rest, all three corner pixels still visible, and a 400 ms ease-in from the same positions on waking.

**Reduced motion (applies to every row):**
- Durations become 0.
- Particles (burst, trail, rain) are not spawned.
- Infinite loops are not started. The element renders in its resting or end state.
- The ambient field paints one static frame.
- Streaming still reveals text; the word fade is instant.

In Flutter, read `MediaQuery.of(context).disableAnimations` once in a `MotionPolicy` inherited widget and consult it inside every effect.

## A. Brand motion (logo)

| # | Name | Trigger | Spec |
|---|---|---|---|
| A1 | **Rail draw** | First appearance of an intro logo: onboarding (all sizes), first view of the list or sidebar header, empty-state logos | Each of the 7 rail stroke layers animates dash offset 1 → 0 with the path length normalised to 1. **1000ms out.** All layers run in sync |
| A2 | **Pixel pop** | Same as A1 | Each pixel group (sorted order *i*, see `logo-geometry.json`) goes from opacity 0, translate(−60, +60) in artwork units, scale 0 about its own centre, to identity. **550ms spring, delay 600ms + i×38ms.** 24 pixels, so the last starts at ~1.47s |
| A3 | **Alive float** | Large logos: onboarding art (300px), lock screen, stubs, pull indicator | Each pixel loops translate (0,0) → (+12, −16) → (0,0) in artwork units. **6000ms easeInOut, while the clock runs**, phase offset −0.41s×i. When A2 is also active, the float starts 2s later with the same phase |
| A4 | **Hop** | Single click or tap on an interactive logo | Pixels jump translate(+28, −40) at 40% and settle. **600ms spring, stagger 18ms×i** |
| A5 | **Replay** | Double-click an interactive logo, or Motion lab | Re-runs A1 and A2 |
| A6 | **Scatter (egg)** | Press and hold an interactive logo for **600ms** | Every pixel gets a random translate in [−450, 450] per axis and a random rotation in ±110°. It moves over **1000ms spring**, holds, and after **1500ms** returns over another 1000ms spring. The loops (A3/A4) are suspended while scattered. Also fires burst C1 (n 22, spread size×1.4, max 6px) at the logo centre |

Interactive logos (A4–A6) are the list header, the sidebar header, the collapsed rail, the onboarding top and art logos, and the settings footer. Decorative logos are not interactive.

## B. Signature surfaces

| # | Name | Trigger | Spec |
|---|---|---|---|
| B1 | **Open corner, rest** | Always | Border drawn on all sides except a `gap`×`gap` square at the top-trailing corner. The three gap pixels float: translate (0,0) → (+3, −3) → (0,0) over **5000ms easeInOut, while the clock runs**, phases 0 / −1.6s / −3.2s |
| B2 | **Open corner, focus/hot** | Composer focused, pending approval card, "hot" surfaces | `gap` animates 22 → 30 (**320ms out**). Border color goes `borderStrong` → `accentBorder` (**120ms**). Pixel opacity goes to 1. Reverse on blur |
| B3 | **Rail grow** | An item becomes selected, active or hovered (desktop) | 3px bar at the start edge, inset 8 top/bottom, radius 3 on the end side. scaleY 0 → 1 about its centre, **320ms spring** |
| B4 | **Rail spark** | Same as B3 (selected rows only) | A 3×3 accent square starts at the rail top (y 4) and moves (+12, −10) while fading 1 → 0. **800ms out, delay 120ms**, once |
| B5 | **Filter slide** | Hover (desktop) or active filter row | Start padding 12 → 16, **220ms out**. The rail uses B3, inset 6 from the start edge |
| B6 | **Atmospheric field** | Onboarding, all settings pages, empty chat, lock screen, stubs | See recipe R4. 34 particles (22 on empty chat). Spawn x = W×(0.35 + rand^0.6 × 0.7); y is within the top 80% for the initial seeding and 20–80% afterwards. Size 2–6px, with an 8% chance of 7–11px. Velocity vx +0.05…0.23, vy −0.05…−0.21 px/frame × depth (0.3–1.2). Life 300–800 frames, alpha = sin(π·life/max) × 0.5 × (x/W) × (1 − 0.6·y/H). Pointer parallax is ±7px × depth with 4% easing per frame. Color is `accent`, re-read every 40 frames |

## C. Pixel particle system (global overlay)

| # | Name | Spec |
|---|---|---|
| C1 | **Burst(x, y, opts)** | Spawns *n* squares (default 10). Size uniform in [min 2, max 5]. Direction is either random 0–2π or `dir ± cone/2` (cone default 1.4 rad). Distance = spread × (0.45 + rand×0.8), spread default 36. Keyframes: start translate(−50%,−50%) opacity 1; end offset by the distance, rotate ±90°, scale 0.35, opacity 0. Duration = dur × (0.7 + rand×0.6), dur default **720ms**, easing **fx**. Optional random delay up to `delay`. Optional gravity adds +grav px to the end y |
| C2 | **Trail(A, B, opts)** | *n* squares (default 14) of size 2–6. From point A (default 90% x, 10% y of A's rect) to point B (default 10% x, 50% y of B's rect) along a quadratic Bézier. The control point is at mid-x ± 40 random (+ `bend`) and y = min(y0, y1) − 40 − rand×60. 9 keyframes at t = 0, 1/8 … 1, each with ±3px jitter, rotate k×20°, scale 1 − 0.5t, and opacity 0 only at the last frame. Duration **620ms + rand×180**, stagger **24ms×i**, easing **trail** |
| C3 | **Rain(n)** | *n* one-pixel bursts (n 50–80) at random x over the container, y in the lower 80%. Each has direction −45° (up-trailing), cone 0.6, size 3–8, spread 0.5×H, **1800ms**. Spawn times are spread randomly over 900ms |

Standard calls:
- **Tool on:** C1 n 7, spread 22, dir −90°, cone 1.6.
- **Copy:** C1 n 8, spread 22, color `success`, anchored at 20% x.
- **Favorite:** C1 n 14, spread 40, color `warning`, anchored at 90% x, 30% y of the row.
- **Star in model list:** n 10, spread 26, `warning`.
- **Key saved:** n 24, spread 70, `success`.
- **Approval approved:** n 18, spread 60, `success`.
- **Onboarding finish:** n 30, spread 120, max 7.
- **Tip:** n 26, spread 80, max 7.
- **Unlock:** n 30, spread 90, max 7.
- **Code copy:** n 8, spread 24, `success`.
- **Settings refresh:** n 8, spread 20.

## D. Chat

| # | Name | Trigger | Spec |
|---|---|---|---|
| D1 | **Send sequence** | Send pressed or Enter (desktop and non-phone forms; Shift+Enter inserts a newline) | **t=0:** the user bubble is appended and runs D2. The conversation moves to the top of the list. **t=120ms:** the assistant placeholder is appended in the **wait** state (D4). **t≈190ms:** trail C2 runs from the last user bubble (10% x, 90% y) to the wait indicator (5% x, 50% y), n 16. **t=120 + 900ms** (1800ms for Deep Research): the reasoning phase (D6) starts if the model reasons, otherwise streaming (D5) starts. On completion the meta row and actions fade in (D8) |
| D2 | **Bubble in** | New user bubble | from opacity 0, translateY +14, scale 0.92 (origin bottom-trailing) → identity. **320ms spring** |
| D3 | **Send slot swap** | Draft empty ↔ text ↔ generating | The slot holds one of **mic** (ghost 36px), **send** (accent gradient, 4px ring) or **stop**. The incoming icon animates from opacity 0, scale 0.5, rotate −40° to identity over **220ms spring**. **Stop** has a 2px progress ring: a conic arc of 25% `accent` on an `accentContainer` track, inset −4, radius 15, rotating 360° per **1100ms linear** |
| D4 | **Wait indicator ("pixel hop")** | Before the first token | Three accent squares: 6×6 at (0, bottom 0), 4×4 at (8, bottom 5) at opacity 0.8, 3×3 at (14, bottom 10) at opacity 0.6. Each hops translate(+2, −5) at 40% and back, **1300ms easeInOut, infinite**, delays 0 / 150 / 300ms. Label in italic 13px `textTertiary`: "Thinking…", "Researching…", "Searching the web…" or "Planning…", depending on the tools used |
| D5 | **Token stream** | Streaming | The engine ticks every **42ms** and reveals 1 word (40% chance of 2). Each newly revealed word fades from opacity 0, color `accentInk` and blur 3px to rest over **450ms out**. Markdown markers are hidden while streaming; the final render applies bold, code and citations. The cursor (8×16 accent block after the last word) blinks 1s in 2 steps (1 ↔ 0.35). A 3×3 accent spark leaves its top-right, travelling (+8, −10) and fading every **1100ms out**. Code blocks count as 12 words and render all at once with D9 |
| D6 | **Reasoning** | Reasoning models | Header "Thinking… Ns" with a 7×7 pulsing square node (opacity 1 ↔ 0.35, 1s) and a live seconds counter (1s ticks). The body is open while live. On finish the header becomes "Thought for N seconds" and the body collapses: grid rows 1fr → 0fr, **320ms out**. The chevron rotates 0 ↔ 90° over 220ms |
| D7 | **Stop** | Stop pressed | Timers are cleared. The message is marked `stopped` (a neutral tag next to the sender). If it was still waiting, the body becomes "Stopped before the first token." Toast: "Stopped. Nothing after this point was charged." |
| D8 | **Meta row** | Message done | Timestamp (mono 11 `textDisabled`), revision switcher "‹ 1/2 ›" if revisions exist, and cost. Actions row: fade in over 220ms |
| D9 | **Code line reveal** | Code block appears fresh | Each line reveals via a clip from the trailing edge (inset-right 100% → 0) plus fade, **400ms out, stagger 40ms per line** |
| D10 | **Image pixel dissolve** | Generated image appears | A canvas over the placeholder is covered by 14px cells in `surfaceRaised`. Over **1600ms**, cell k with random r ∈ [0,1) and row y uses k = t×1.25 − r×0.9 − (y/H)×0.35. If k < 0 the cell stays solid. For 0 ≤ k < 0.2 it flashes `accent` with alpha 1 − 5k. After that it is gone |
| D11 | **Model pill morph** | Model changed | Trail C2 from the tapped model row's rect (captured before the route closes) to the header pill: n 18, from 5% x / 50% y to 10% x / 50% y. Delay 260ms on phone (after pop) or 120ms on split. The pill label re-enters with a clip wipe from the start edge (inset-end 100% → 0, opacity 0.2 → 1) over **480ms out**. The pill flashes a 1px `accentBorder` + 4px `accentContainer` ring for **700ms** |
| D12 | **Copy morph** | Copy action or code copy | Copy icon → check icon (`success`) via D3 swap. Burst C1 success. Toast "Copied to clipboard" / "Code copied". Reverts after **1400ms** |
| D13 | **Read aloud** | Read aloud toggled | The icon is replaced by an equalizer: 3 bars 14px tall in `accentInk`, each looping height 30% ↔ 100% over **800ms easeInOut**, phases 0 / −0.3 / −0.55s. Auto-stops after 5s in the prototype (in production, when TTS ends) |
| D14 | **Tool toggle** | Web search / Deep Research / Agent Mode | Fill goes to `accentContainer` + 1px `accentBorder` inset. The icon pulses to scale 1.25 and rotate −8° at 40%, **320ms spring**, with burst C1 (tool preset). A mono 10.5 `accentInk` note in the spacer lists the active tools ("Web search · Deep Research") and scales in (chipIn, 220ms spring from scale 0.8). With Agent Mode on, the spacer shows the **autonomy chip** instead (pill, `accentContainer`, shield icon, current autonomy label, chevron) |
| D15 | **Tray tile in** | Attachment added | 80×80 tile from translateY +12, scale 0.8, opacity 0. **320ms spring** |
| D16 | **Voice recording** | Mic pressed | The text field is replaced by: [× cancel tool] [red 8×8 pulsing square + mono timer 0:SS in `danger`] [48-bar waveform] [send-style ✓]. Bars are 3px wide with 2px gaps, radius 1, `accent`, with opacity rising 0.35 → 1 from oldest to newest. Every **100ms** the waveform shifts left and a new bar is appended at height 4 + |sin(t×0.5)|×14×rand + rand×8 (range 4–26px). The height transition is 90ms linear |
| D17 | **Jump to latest** | Transcript scrolled more than 400px from the bottom | A 36px round button, end 16, above the composer, pops in (chipIn). Tap to smooth-scroll to the end |
| D18 | **Auto-scroll** | New content while within 260px of the bottom | Smooth scroll to the end (instant under reduced motion) |
| D19 | **Empty chat greeting** | Empty chat shown | Each character of "Good evening, *Alex*" rises from translateY 0.4em, rotate 4° and opacity 0 over **600ms out, stagger 22ms**. The subtitle fades in over 600ms after a 400ms delay. The suggestion cards stagger (E1) starting at index 8 |
| D20 | **Suggestion hover** | Desktop hover | Card lifts −2px, the border goes to `accentBorder`, and the shadow becomes `shadowAccentGlow`. The icon tile shifts (+2, −2) and rotates −8° (220ms spring) |

## E. Lists, navigation, overlays

| # | Name | Spec |
|---|---|---|
| E1 | **List stagger** | Children fade in and rise 6px, **320ms out**, delay min(i, 24) × 24ms. Runs **only on the first view** of the conversation list or sidebar per session, and on every open of model lists, search results, settings groups and the memory list |
| E2 | **Mobile push / pop** | Push: new route from translateX +28, scale 0.99, opacity 0 → identity, **320ms out**. Pop: revealed route from translateX −18. Mirrored in RTL. Desktop platforms use a 120ms fade only |
| E3 | **Bottom sheet** | Enter translateY 100% → 0 over **320ms out**. Exit to 100% over **220ms inOut**. Scrim fades 220ms. **Drag to dismiss** from the grab handle (36×4 bar in a 24px zone) or the header: follows the finger 1:1 (downward only) and dismisses if the offset is over 110px or velocity is over 0.8 px/ms, otherwise springs back |
| E4 | **Dialog** | Enter from scale 0.96 + opacity 0, **220ms out**. Exit to scale 0.97 + fade, 120ms. Header icon circle (56px) pops from scale 0.4, rotate −20° and opacity 0 over **480ms spring** |
| E5 | **Menu** | Enter from scale 0.94, translateY −6 and opacity 0, **220ms out**. Transform origin is the anchor corner: top-end when below the trigger, bottom-end when flipped above. Items stagger (E1) at **18ms** |
| E6 | **Toast** | Enter from translateY +16, scale 0.94 and opacity 0, **320ms spring**. Exit to +10 / 0.96 / 0 over 220ms inOut. Shown for info and success 2s, warnings 4s, and 4s when there is an action (e.g. Undo). Max 3 stacked |
| E7 | **Swipe row (phone)** | Horizontal drag starts after 8px when |dx| > |dy|. The row follows the finger, clamped to ±140. Behind it: toward the end edge a `warningContainer` panel with a star and "Favorite/Unfavorite"; toward the start edge a `dangerContainer` panel with trash and "Delete". Past **90px** the label scales to 1.12 ("armed") and the star fills. Release past 90 fires the action; otherwise the row springs back over **320ms spring** |
| E8 | **Long press** | 520ms without moving more than 8px opens the context menu, with a 10ms haptic tick. Right-click does the same on desktop |
| E9 | **Delete with undo** | The row is removed immediately. Toast "Chat deleted" with an **Undo** action restores the previous list |
| E10 | **Settings row hover** (desktop) | Background goes to `surfaceRaised`. Rail B3. The icon tile rotates −6° and scales 1.06 (220ms spring), and its color goes to `accentInk`. The chevron shifts +3px (inline end) |
| E11 | **Switch** | 44×26 track. The thumb (18px, radius 9) slides between inset 4 and 22 over **220ms spring**. On press the thumb widens to 24 (a squash, anchored to its side). Track colors cross-fade over 120ms |
| E12 | **New chat hover** | Lift −1px, fill `accentContainerStrong`, plus icon rotates 90° (**320ms spring**) |
| E13 | **Star pop** | Favorite on: at 40% scale 1.4 and rotate 18°, then settle, **550ms spring**, plus burst |
| E14 | **Accent / theme wave** | Choosing an accent or theme captures the current frame and reveals the new theme through a growing circle centred on the tap point, radius 0 → 160vmax, **700ms fx**. Recipe R9. Plain crossfade fallback. Also used by the viewer toggle |
| E15 | **CTA pixel shimmer** | On hover (desktop) or press: a checker of 6px squares (3×3 lit) in white at 34% alpha, masked by a diagonal 100° band 16% wide, sweeps across the button over **1200ms inOut**. The CTA also lifts −2px and its glow grows to 0 16 36 −12 `accentGlow` |
| E16 | **Page indicator** | Onboarding dots are 6×6 squares with radius 2. The active one grows to 22 wide and turns `accent`. **320ms spring** |
| E17 | **Onboarding page change** | Copy column enters from translateX +40 (−40 going back) and opacity 0, **550ms out**. Hero chars rise (as D19) over 700ms, stagger 20ms, +80ms delay. Body fades over 600ms after 350ms. Benefits and feature tiles stagger 70/60ms from 450/400ms. Language rows stagger 40ms from 300ms. The wide-layout art logo runs A4-like `lgHop2` (translateY −18, rotate −3° at 40%) over 700ms spring |
| E18 | **Onboarding finish** | "Start chatting" plays shimmer E15 plus burst C1 (onboarding preset), then after 550ms resets to the home route |

## F. Settings, data and security

| # | Name | Spec |
|---|---|---|
| F1 | **Key field validate** | "Save and validate" puts the field in a busy state: a highlight band (30% width, `accentContainerStrong`) scans left → right every 1s inOut, and the button shows D4 + "Validating…". Success after ~1.3s: state card → "API key configured" (success), burst C1 success, toast. Failure: the border goes to `danger` and the field shakes (x −6 → +5 → −3 → 0, 400ms), plus a warning toast |
| F2 | **Password strength** | 4 segments of 4px with 4px gaps, radius 2. Filled count = criteria met; color is danger (≤1), warning (2) or success (≥3), transitioning over 220ms |
| F3 | **Recovery phrase reveal** | 12 word cells (min 120px grid). Hidden state blurs each word 6px at opacity 0.6. Reveal removes the blur (320ms) and the cells stagger (E1, 45ms, 400ms) |
| F4 | **Confirm phrase error** | A wrong pick shakes the whole group (450ms) |
| F5 | **PIN** | 6 squares of 14×14, radius 3, 1.5px `borderStrong` inset, gap 14. A filled square goes to `accent`, scale 1.15, rotate 45° (**220ms spring**, a diamond). Wrong PIN: all turn `danger`, the row shakes (450ms), and it clears after 500ms. The hint appears after 3 failures. **Success:** trail C2 from the dots to the logo (n 20), then after 450ms burst C1 (unlock preset), and the screen scales to 1.06 while fading over 600ms inOut, then pops the route |
| F6 | **Pixel progress** | 24 square cells in a grid with 3px gaps and radius 2. Cell i lights (`accent`, scale 1.08, 220ms spring) when i < round(p×24). Used for backup, restore and update downloads |
| F7 | **Stats count-up** | Numbers animate 0 → value over **900ms** with a cubic ease-out, 1 − (1−k)³. Re-runs when the range segment changes |
| F8 | **Pixel activity chart** | 7 columns (max 26px wide) of stacked 8px-tall bars, radius 2, gap 3, from the bottom, height ≈ value/max × 14 cells. Each cell pops from translateY −14, scale 0.6 and opacity 0, **350ms spring**, delay col×50 + row×22ms. Other days use `accentContainerStrong`; today uses `accent` with a 12px glow |
| F9 | **Provider bar** | A 12px segmented bar with radius 4 and 2px gaps. Segments grow scaleX 0 → 1 from the start edge over **800ms out**, staggered 120ms |
| F10 | **Sync hero** | Device tile → a 2px line with three 4×4 accent pixels travelling left → right (**1800ms linear**, phases 0 / −0.6 / −1.2s) → a round 34px lock badge in `successContainer` → a line travelling in reverse → cloud tile. Off: the pixels are removed. "Sync now" spins its refresh icon 1s linear while busy |
| F11 | **Conflict resolve** | Pressing Keep local / remote / both fires a success burst and removes the card after 200ms |
| F12 | **Memory forget** | The item slides +40px while fading and collapses its height to 0, **350ms inOut**. Toast with Undo |
| F13 | **Hermes status pulse** | 10×10 square (radius 3) in `success` with a ring expanding to 10px and fading, **1800ms infinite** |
| F14 | **Autonomy meter** | 3 segments of 6px, radius 2. Segments ≤ level turn `accent` (220ms out) |
| F15 | **Device code** | Each character of the code staggers in (E1, 50ms, spring) |
| F16 | **Slider thumb** | 20×20 thumb with radius 6 and a 4px `accentContainer` ring. While dragging it scales to 1.2 and rotates 45° (spring) |
| F17 | **Sync-status dot** | 6×6 square (radius 2) in `success`, opacity 1 ↔ 0.35, **2400ms easeInOut infinite** (user footer, profile) |
| F18 | **Motion token gallery** | Tapping a row runs an 8px accent square across the row at that token's duration with easeOut |

## G. Flutter mapping cheatsheet

| CSS / prototype | Flutter |
|---|---|
| `transition` on hover / press | `Interactive` with `AnimatedContainer` / `AnimatedScale` using `AppMotion.fast`/`med` and `AppCurves.out` |
| `@keyframes … both` one-shot | `AnimationController` + `TweenSequence`, or `flutter_animate` if already a dependency |
| Stagger | `Interval((i*24)/total, …)` on one controller, or per-item delayed controllers capped at 24 items |
| Spring easing (overshoot) | `Cubic(0.34, 1.56, 0.64, 1)`. Keep this exact curve rather than a `SpringSimulation`, so timing matches the tokens |
| Particles | One `PixelFxOverlay` (an `OverlayEntry` above the app, `IgnorePointer`) with a single `Ticker` and a `CustomPainter`. Callers pass global rects from `RenderBox.localToGlobal` |
| Ambient field | `CustomPainter` driven by a `Ticker`, wrapped in `RepaintBoundary`, paused by `TickerMode` when offscreen |
| Clip wipes | `ClipRect` with `Align(widthFactor: t)`, or a `ShaderMask` for the shimmer |
| Circular reveal | `RepaintBoundary.toImage()` snapshot of the old frame over the new tree, with a `ClipPath` inverse circle growing (recipe R9) |
