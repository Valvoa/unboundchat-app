# 06 · Flutter recipes

Reference implementations for the signature pieces. They are sketches: adapt them to the codebase's naming (`context.chroma`, `AppMotion`, `AppCurves`) and lint rules. Every recipe respects `MotionPolicy.of(context).reduced` (a thin `InheritedWidget` over `MediaQuery.disableAnimations` and any in-app override).

```dart
// motion_policy.dart
class AppCurves {
  static const out = Cubic(0.2, 0.7, 0.2, 1);
  static const inOut = Cubic(0.4, 0, 0.2, 1);
  static const spring = Cubic(0.34, 1.56, 0.64, 1);
}
class MotionPolicy extends InheritedWidget {
  const MotionPolicy({super.key, required this.reduced, required super.child});
  final bool reduced;
  static MotionPolicy of(BuildContext c) => c.dependOnInheritedWidgetOfExactType<MotionPolicy>()!;
  Duration d(Duration x) => reduced ? Duration.zero : x;
  @override bool updateShouldNotify(MotionPolicy o) => o.reduced != reduced;
}
```

---

## R1 · Animated logo (`AnimatedUbLogo`)
The static appearance must equal `assets/logo.svg`. Build it from `assets/logo-geometry.json` with a `CustomPainter`, so the rail can be drawn progressively and each pixel can be transformed on its own.

```dart
class AnimatedUbLogo extends StatefulWidget {
  const AnimatedUbLogo({super.key, this.size = 48, this.intro = false, this.alive = false, this.interactive = false});
  final double size; final bool intro, alive, interactive;
  @override State<AnimatedUbLogo> createState() => _S();
}
class _S extends State<AnimatedUbLogo> with TickerProviderStateMixin {
  late final AnimationController draw = AnimationController(vsync: this, duration: const Duration(milliseconds: 1000));
  late final AnimationController pop  = AnimationController(vsync: this, duration: Duration(milliseconds: 600 + 23*38 + 550));
  late final AnimationController float = AnimationController(vsync: this, duration: const Duration(seconds: 6));
  late final AnimationController hop  = AnimationController(vsync: this, duration: const Duration(milliseconds: 600 + 23*18));
  late final AnimationController scatter = AnimationController(vsync: this, duration: const Duration(milliseconds: 1000));
  List<Offset> _scatterTo = const []; List<double> _rot = const [];
  // init: if intro -> draw.forward(); pop.forward(); if alive -> float.repeat() (start after 2s when intro)
  // long-press 600ms: randomize _scatterTo (±450 artwork units) and _rot (±110°), scatter.forward(); after 1500ms scatter.reverse()
  // tap: hop.forward(from: 0); double-tap: draw/pop.forward(from: 0)
  @override Widget build(BuildContext context) => Semantics(label: 'UnboundChat', image: true,
    child: GestureDetector(/* see 05 for gesture timings */ child: RepaintBoundary(child: CustomPaint(size: Size.square(widget.size),
      painter: UbLogoPainter(draw: draw, pop: pop, float: float, hop: hop, scatter: scatter, scatterTo: _scatterTo, rot: _rot)))));
}
```
Painter essentials:
- Scale the canvas by `size/1024`, then `translate(15, -70)`.
- **Rail:** build a `Path` from the SVG `d`. Before painting, take `path.computeMetrics()` and draw `metric.extractPath(0, metric.length * drawT)` for each of the 7 stroke layers (width, color and opacity as in the JSON; round cap and join). The `rail-cyan` gradient is a `ui.Gradient.linear(Offset(236,818), Offset(760,304), …)` in artwork space.
- **Pixels:** iterate the **sorted** list. For pixel *i*:
  - Pop: `t = Interval((600 + i*38)/popTotal, (600 + i*38 + 550)/popTotal, curve: AppCurves.spring)`. Offset = lerp((−60, 60), 0, t); scale = t; opacity = t.clamp(0, 1).
  - Float: `phase = (float.value + i*0.41/6) % 1`; offset += (12, −16) × (0.5 − 0.5·cos(2π·phase)).
  - Hop: local `t` with stagger 18ms; offset += (28, −40) × bump(t), where bump peaks at 0.4.
  - Scatter: offset += scatterTo[i] × spring(scatter.value); rotate rot[i] × value.
  - Apply the transforms about the pixel centre, then draw the 4 layers: glow 38, glow 24, outline 12, gradient fill + 1px stroke. The spark gets a plain fill only.
- **Reduced motion:** controllers jump to their end values, and float, hop and scatter are disabled.

## R2 · Open corner border (`OpenCornerBox`)
```dart
class OpenCornerBox extends StatelessWidget {
  const OpenCornerBox({super.key, required this.child, this.radius = 20, this.hot = false, this.pixelColor, this.borderColor});
  // Draws: background via DecoratedBox (caller), border via CustomPaint(foregroundPainter), 3 pixels via Positioned.
  // Animate gap 22 -> 30 and color with TweenAnimationBuilder(duration: AppMotion.slow, curve: AppCurves.out) on `hot`.
}
class OpenCornerPainter extends CustomPainter {
  OpenCornerPainter({required this.gap, required this.radius, required this.color, required this.rtl});
  final double gap, radius; final Color color; final bool rtl;
  @override void paint(Canvas c, Size s) {
    final rr = RRect.fromRectAndRadius(Offset.zero & s, Radius.circular(radius)).deflate(0.5);
    final p = Paint()..style = PaintingStyle.stroke..strokeWidth = 1..color = color;
    c.save();
    // clip away the corner square [W-gap, 0, W, gap] (or [0,0,gap,gap] in RTL)
    final cut = rtl ? Rect.fromLTWH(0, 0, gap, gap) : Rect.fromLTWH(s.width - gap, 0, gap, gap);
    c.clipPath(Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & s), Path()..addRect(cut)));
    c.drawRRect(rr, p);
    c.restore();
  }
  @override bool shouldRepaint(OpenCornerPainter o) => o.gap != gap || o.color != color || o.rtl != rtl || o.radius != radius;
}
```
- **Pixels:** a `SizedBox(gap×gap)` at the top-end holding three `Positioned` squares:
  - 5×5 at (left 1, bottom 5)
  - 4×4 at (left 45%, top 35%)
  - 3×3 at (right 2, top 1)
  - radius 1, colored `pixelColor ?? chroma.accent`, opacity .7/.7/.5 at rest and 1 when hot.
- **Float:** give each pixel a `Transform.translate` driven by one repeating 5s controller with phase offsets 0, −1.6s and −3.2s, amplitude (3, −3). In RTL, wrap the group in `Transform.flip(flipX: true)`.
- **Uses:** composer card (hot = focused), dialogs, profile card, state cards, approval card (hot while pending, `pixelColor = warning`), sync hero, Hermes gateway card, upgrade nudge, search palette, model dialog.

## R3 · Pixel FX overlay (`PixelFx`)
One overlay for the whole app:
```dart
class PixelFx {
  static void burst(BuildContext ctx, Offset globalCenter, {int n = 10, double spread = 36, double min = 2, double max = 5,
      double? dir, double cone = 1.4, Duration dur = const Duration(milliseconds: 720), Color? color, double grav = 0});
  static void burstAt(BuildContext ctx, GlobalKey key, {double ax = .5, double ay = .5, /* same opts */});
  static void trail(BuildContext ctx, Rect from, Rect to, {int n = 14, Offset a = const Offset(.9, .1), Offset b = const Offset(.1, .5),
      Duration dur = const Duration(milliseconds: 620), Duration gap = const Duration(milliseconds: 24), double bend = 0, Color? color});
  static void rain(BuildContext ctx, {int n = 60, Color? color});
}
```
- **Host:** `PixelFxHost` is inserted once above the `Navigator` (in `MaterialApp.builder`). It is a `Stack` whose last child is `IgnorePointer(child: CustomPaint(painter: _FxPainter(particles)))`, repainted by a single `Ticker` that only runs while particles exist.
- **Particle:** `{Offset start, Offset end (or a list of 9 bezier samples for trails), double size, double rot, Duration delay, Duration dur, Curve curve, Color color}`. At time t, compute progress `k = curve.transform(((now - born - delay)/dur).clamp(0, 1))`. Position = lerp over the samples; scale = 1 → 0.35 (bursts) or 1 → 0.5 (trails); opacity = 1 → 0 (trails: 1 until the last sample, then 0); rotation = k × rot. Draw an `RRect` (radius 1) centred on the position.
- **Trail sampling:** control point `c = ((x0+x1)/2 ± 40·rand + bend, min(y0, y1) − 40 − 60·rand)`. Sample the quadratic Bézier at t = 0…1 in 8 steps with ±3px jitter; per-step rotation is k·20°.
- **Reduced motion:** every call returns immediately.
- **Model pill trail:** capture the tapped row's global rect **before** popping the picker, then look up the header pill's rect with a `GlobalKey` 260ms (phone) or 120ms (split) later.

## R4 · Ambient pixel field (`PixelField`)
A `CustomPainter` with a `Ticker`, constants from 02-motion B6. Wrap it in `RepaintBoundary` and `IgnorePointer`, and place it behind content in `AppCanvas(tone: atmospheric)`. For pointer parallax, use a `MouseRegion`/`Listener` on the page that updates a normalized target, and ease 4% per frame. Pause via `TickerMode.of(context)`. Reduced motion paints the seeded particles once without moving them.

## R5 · Streaming text
The engine already exists; keep the real SSE/token stream. On the UI side:
- Keep a `List<_Word>` for the streaming paragraph, each with `bornAt`. Render via `Text.rich` with a `WidgetSpan` or custom `TextSpan` per word: opacity = `((now - bornAt)/450ms).clamp(0, 1)` with `AppCurves.out`. Color lerps `accentInk → textPrimary` and blur 3 → 0. For blur, wrap recent words (< 450ms old) in `ImageFiltered`, or simply skip blur on low-end devices.
- Append a `WidgetSpan` cursor: 8×16 `accent`, radius 1, blinking in 2 steps every 1s, plus a spark square animated as in D5.
- Markdown markers stay hidden during streaming. Swap to the full markdown widget when the message completes, without animating.
- Code fences render as a code-block widget with D9 line reveal (`ClipRect` + `Align(widthFactor)` per line, staggered 40ms).
- The wait indicator (3 hopping squares) shows until the first token. Its label comes from the request type.

## R6 · Pixel reveal (generated image)
Show the placeholder and fetch the image. Once decoded, stack the `Image` under a `CustomPaint` grid of 14px cells with the D10 formula, driven by a 1600ms controller. Remove the overlay when complete.

## R7 · Rail indicator
```dart
class RailIndicator extends StatelessWidget { // place in a Stack at start edge
  const RailIndicator({super.key, required this.active, this.inset = 8, this.spark = false});
  // AnimatedScale(scale: active?1:0, alignment: Alignment.center, duration: AppMotion.slow, curve: AppCurves.spring)
  //   -> Container(width: 3, decoration: BoxDecoration(color: chroma.accent, borderRadius: BorderRadiusDirectional.horizontal(end: Radius.circular(3))))
  // spark: one-shot 800ms (delay 120) 3x3 square translate (0,0)->(12,-10), opacity 1->0, starting at top: inset-4
}
```
`AnimatedScale` scales both axes. Use a `ScaleTransition` with an explicit `Matrix4.diagonal3Values(1, t, 1)` for Y-only scaling.

## R8 · CTA shimmer
`ShaderMask(blendMode: BlendMode.srcATop)` over a `CustomPaint` checker (6px pattern, a lit 3×3 square per cell, white @34%). The mask is a `LinearGradient` angled 100° with stops [0.42, 0.5, 0.58] (transparent / white / transparent), offset by −W…+2W over 1200ms inOut. Play it on desktop hover and on tap-down.

## R9 · Circular theme / accent reveal
1. Keep the app and lock subtree mounted inside `ThemeRevealHost`'s `RepaintBoundary`; changing capture admission must not reparent or recreate the app.
2. Capture only when lock state is resolved and unlocked, the local partition is ready, and the current owner has painted a frame. Pin the privacy revision before awaiting `RenderRepaintBoundary.toImage()` and check it again before publishing the image.
3. Apply the new theme and accent immediately.
4. Insert an overlay that paints `img` clipped by the **inverse** of a circle centred on the tap point. Its radius animates 0 → `hypot(max(dx, W−dx), max(dy, H−dy))` over 700ms `AppCurves.out`. The old frame shrinks away, revealing the new theme underneath.
5. Remove the overlay and dispose its image. Under reduced motion, skip it (instant switch); enabling reduced motion during a reveal immediately discards the retained frame.

Locking, unresolved lock state and every partition-owner/readiness change revoke
the active reveal and any capture in flight. Images from a revoked revision must
never paint, including an A-to-B-to-A account transition. This applies to both
explicit theme/accent actions and system-brightness changes. Theme changes still
apply when a capture is refused or fails. Reserve the capture owner before any
await so concurrent choices cannot release its image or flags. Recheck reduced
motion after capture, delayed apply and frame completion before publication.

## R10 · Swipe row (phone)
A `GestureDetector(onHorizontalDragUpdate/End)` over a `Stack`: the background panels sit under a `Transform.translate(Offset(dx, 0))` row.
- Clamp dx to ±140 and arm at 90 (HapticFeedback.selectionClick once when crossing).
- On end: if armed, run the action and animate back; otherwise animate back with `AppCurves.spring` over 320ms.
- Direction is logical. Multiply by −1 in RTL.
- Do not use `Dismissible`: we want spring-back plus an action, not removal on swipe. Delete removes the row and shows the Undo toast.

## R11 · PIN pad
- **Dots:** `AnimatedContainer`s (14×14, radius 3). The filled state rotates 45° and scales 1.15 via `AnimatedRotation` + `AnimatedScale` with `AppCurves.spring`.
- **Wrong PIN:** `TweenSequence` x-offsets [0, −6, 5, −3, 0] over 450ms, and every dot's color → danger.
- **Success:** `PixelFx.trail(dotsRect, logoRect, n: 20)`; after 450ms `burst(unlock)`; then `ScaleTransition` 1 → 1.06 + `FadeTransition` 1 → 0 over 600ms inOut before popping.

## R12 · Pixel progress, pixel chart, count-up
- **Progress:** a `Wrap`/`GridView` of 24 `AnimatedContainer` squares. `on = i < (p*24).round()`.
- **Chart:** columns of `TweenAnimationBuilder` cells with delays col×50 + row×22ms, each tweening translateY −14 → 0, scale .6 → 1 and opacity 0 → 1 with the spring curve.
- **Count-up:** `TweenAnimationBuilder<double>(tween: Tween(begin: 0, end: v), duration: 900ms, curve: Cubic(0.33, 1, 0.68, 1))`, formatted with `NumberFormat.decimalPattern(locale)`.

## R13 · Sheets on desktop, menus, toasts
Keep `showAppSheet` and branch on platform:
- **Android/iOS:** a modal bottom sheet with the custom enter/exit curves from E3. Implement drag-to-dismiss with a `DraggableScrollableSheet` or a manual `VerticalDragGestureRecognizer` (threshold 110px or 0.8 px/ms).
- **Desktop:** `showAppDialog` with the E4 transition via `transitionBuilder`.
- **Menus:** `showMenu` with a custom `PopupRoute` that animates scale .94 → 1 from the anchor corner, with an 18ms item stagger.
- **Toasts:** a `SnackBar` replacement in an overlay queue (max 3) with E6 motion.
