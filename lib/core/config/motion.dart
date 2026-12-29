// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

/// Canonical semantic motion tokens for the design language.
///
/// Every nonrepeating transition settles within [deliberate]. Ambient status
/// loops use the separate pulse durations and must be synchronized through
/// [syncRepeating] so reduced motion never leaves a ticker running.
abstract final class AppMotion {
  AppMotion._();

  /// State changes that should not animate.
  static const Duration instant = Duration.zero;

  /// Color, border, opacity transitions.
  static const Duration fast = Duration(milliseconds: 120);

  /// Shadow, transform, layout.
  static const Duration med = Duration(milliseconds: 220);

  /// Preferred semantic name for [med].
  static const Duration standard = med;

  /// Page transitions, large reveals.
  static const Duration slow = Duration(milliseconds: 320);

  /// One-off emphasis, never for routine navigation.
  static const Duration deliberate = Duration(milliseconds: 480);

  /// Delay between the first few items in a bounded list reveal.
  static const Duration stagger = Duration(milliseconds: 24);

  /// Brisk ambient pulse for recording and other urgent live state.
  static const Duration ambientFast = Duration(milliseconds: 800);

  /// Default ambient status cadence.
  static const Duration ambient = Duration(milliseconds: 1000);

  /// Calm ambient cadence for long-running work.
  static const Duration ambientSlow = Duration(milliseconds: 1600);

  /// Standard "ease-out" — most hover transitions.
  static const Cubic easeOut = Cubic(0.2, 0.7, 0.2, 1);

  /// Symmetric ease-in-out.
  static const Cubic easeInOut = Cubic(0.4, 0.0, 0.2, 1);

  /// Overshoot spring — icon rotates, left-rail indicators.
  static const Cubic easeSpring = Cubic(0.34, 1.56, 0.64, 1);

  /// Easing for decorative pixel effects.
  static const Cubic easeFx = easeOut;

  /// Easing for a pixel trail.
  static const Cubic easeTrail = easeInOut;

  /// Easing for a number counting up.
  static const Cubic easeCountUp = Cubic(0.33, 1, 0.68, 1);

  /// Whether the current media environment requests immediate final states.
  static bool reduce(BuildContext context) {
    return MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context);
  }

  /// Resolve a duration against the platform accessibility preference.
  static Duration accessible(BuildContext context, Duration duration) =>
      reduce(context) ? instant : duration;

  /// Drive a binary reveal controller or put it directly at its final state.
  static void syncToggle(
    BuildContext context,
    AnimationController controller, {
    required bool active,
  }) {
    if (reduce(context)) {
      controller.stop();
      controller.value = active ? 1 : 0;
      return;
    }
    if (active) {
      controller.forward();
    } else {
      controller.reverse();
    }
  }

  /// Start an ambient loop only while it is useful and motion is permitted.
  ///
  /// [restingValue] should be the clearest static state for the status: fully
  /// visible for opacity pulses, zero for rotation/blink controllers.
  static void syncRepeating(
    BuildContext context,
    AnimationController controller, {
    required bool active,
    bool reverse = false,
    double restingValue = 0,
  }) {
    if (!active || reduce(context)) {
      controller.stop();
      controller.value = restingValue;
      return;
    }
    if (!controller.isAnimating) {
      controller.repeat(reverse: reverse);
    }
  }
}

/// Decorative Open Rail motion. Loops use [AppMotion.syncRepeating].
abstract final class AppMotionFx {
  AppMotionFx._();

  /// Test hook for ambient decoration; semantic state still renders normally.
  @visibleForTesting
  static bool debugAmbientLoopsEnabled = true;

  /// Whether the test harness permits ambient decoration loops.
  static bool get ambientLoopsEnabled => debugAmbientLoopsEnabled;

  // Logo.
  /// Rail stroke reveal during the first logo appearance (A1).
  static const Duration logoDraw = Duration(milliseconds: 1000);

  /// Pause before logo pixels begin entering (A2).
  static const Duration logoPopDelay = Duration(milliseconds: 600);

  /// Spacing between successive logo pixel entrances (A2).
  static const Duration logoPopStagger = Duration(milliseconds: 38);

  /// Spring entrance of each loose logo pixel (A2).
  static const Duration logoPop = Duration(milliseconds: 550);

  /// One breathing cycle of an alive logo's pixels (A3).
  static const Duration logoFloat = Duration(milliseconds: 6000);

  /// Phase offset between neighbouring alive logo pixels (A3).
  static const Duration logoFloatPhase = Duration(milliseconds: 410);

  /// Wait after the intro before alive pixels start drifting (A3).
  static const Duration logoFloatIntroDelay = Duration(milliseconds: 2000);

  /// Spring jump and return after a logo tap (A4).
  static const Duration logoHop = Duration(milliseconds: 600);

  /// Offset between successive jumping logo pixels (A4).
  static const Duration logoHopStagger = Duration(milliseconds: 18);

  /// Spring travel of scattered logo pixels (A6).
  static const Duration logoScatter = Duration(milliseconds: 1000);

  /// Pause at the far end before scattered pixels return (A6).
  static const Duration logoScatterHold = Duration(milliseconds: 1500);

  /// Press needed to trigger the logo escape hatch (A6).
  static const Duration logoLongPress = Duration(milliseconds: 600);

  // Open corner and rail.
  /// One drift cycle for loose corner pixels (B1).
  static const Duration openCornerFloat = Duration(milliseconds: 5000);

  /// One upward flight of a selected rail spark (B4).
  static const Duration railSpark = Duration(milliseconds: 800);

  /// Pause between selection and rail spark flight (B4).
  static const Duration railSparkDelay = Duration(milliseconds: 120);

  // Particles.
  /// Base duration of a square burst (C1).
  static const Duration burst = Duration(milliseconds: 720);

  /// Base travel duration along a curved pixel trail (C2).
  static const Duration trail = Duration(milliseconds: 620);

  /// Maximum extra travel time for each trail pixel (C2).
  static const Duration trailJitter = Duration(milliseconds: 180);

  /// Departure gap between trail pixels (C2).
  static const Duration trailStagger = Duration(milliseconds: 24);

  /// Base travel duration of rising rain pixels (C3).
  static const Duration rain = Duration(milliseconds: 1800);

  /// Window over which rain pixels begin rising (C3).
  static const Duration rainSpawnWindow = Duration(milliseconds: 900);

  // Chat.
  /// One cycle of the three waiting squares (D4).
  static const Duration waitHop = Duration(milliseconds: 1300);

  /// Phase gap between waiting squares (D4).
  static const Duration waitHopStagger = Duration(milliseconds: 150);

  /// One rotation of the stop button's progress arc (D3).
  static const Duration stopRing = Duration(milliseconds: 1100);

  /// One dim and bright cycle of the streaming cursor (D5).
  static const Duration cursorBlink = Duration(milliseconds: 1000);

  /// Flight time of the streaming cursor spark (D5).
  static const Duration cursorSpark = Duration(milliseconds: 1100);

  /// Arrival fade of a streamed word (D5).
  static const Duration wordFade = Duration(milliseconds: 450);

  /// Clip reveal of one new code line (D9).
  static const Duration codeLineReveal = Duration(milliseconds: 400);

  /// Gap between new code line reveals (D9).
  static const Duration codeLineStagger = Duration(milliseconds: 40);

  /// Pixel-cell reveal of a generated image (D10).
  static const Duration imageDissolve = Duration(milliseconds: 1600);

  /// Clip reveal of a changed model pill label (D11).
  static const Duration pillWipe = Duration(milliseconds: 480);

  /// Border and ring flash on a changed model pill (D11).
  static const Duration pillFlash = Duration(milliseconds: 700);

  /// Time before a copied check icon returns to copy (D12).
  static const Duration copyRevert = Duration(milliseconds: 1400);

  /// One equalizer-bar height cycle during speech (D13).
  static const Duration readAloudBar = Duration(milliseconds: 800);

  /// Rise and fade of a greeting character (D19).
  static const Duration greetingChar = Duration(milliseconds: 600);

  /// Arrival gap between greeting characters (D19).
  static const Duration greetingCharStagger = Duration(milliseconds: 22);

  /// Pause before the greeting subtitle appears (D19).
  static const Duration greetingSubtitleDelay = Duration(milliseconds: 400);

  /// Pause after send before the assistant wait state (D1).
  static const Duration sendPlaceholderDelay = Duration(milliseconds: 120);

  /// Pause after send before the pixel trail starts (D1).
  static const Duration sendTrailDelay = Duration(milliseconds: 190);

  /// Wait for a phone route pop before the model trail (D11).
  static const Duration modelTrailDelayPhone = Duration(milliseconds: 260);

  /// Wait for a split-pane change before the model trail (D11).
  static const Duration modelTrailDelaySplit = Duration(milliseconds: 120);

  /// Spring pop of a newly favorited model star (E13).
  static const Duration starPop = Duration(milliseconds: 550);

  /// Interval between waveform samples during recording (D16).
  static const Duration voiceTick = Duration(milliseconds: 100);

  /// Height smoothing of a new waveform sample (D16).
  static const Duration voiceBarTransition = Duration(milliseconds: 90);

  // Onboarding.
  /// Transition between onboarding pages.
  static const Duration onboardingPage = Duration(milliseconds: 550);

  /// Arrival of the onboarding hero artwork.
  static const Duration onboardingHero = Duration(milliseconds: 700);

  /// Arrival gap between hero elements.
  static const Duration onboardingHeroStagger = Duration(milliseconds: 20);

  /// Pause before the hero starts appearing.
  static const Duration onboardingHeroDelay = Duration(milliseconds: 80);

  /// Arrival of onboarding body copy.
  static const Duration onboardingBody = Duration(milliseconds: 600);

  /// Pause before onboarding body copy appears.
  static const Duration onboardingBodyDelay = Duration(milliseconds: 350);

  /// Arrival gap between onboarding benefit rows.
  static const Duration onboardingBenefitStagger = Duration(milliseconds: 70);

  /// Pause before the first benefit row.
  static const Duration onboardingBenefitDelay = Duration(milliseconds: 450);

  /// Arrival gap between onboarding choice tiles.
  static const Duration onboardingTileStagger = Duration(milliseconds: 60);

  /// Pause before the first onboarding choice tile.
  static const Duration onboardingTileDelay = Duration(milliseconds: 400);

  /// Pause before the first onboarding key-flow line.
  static const Duration onboardingKeylineDelay = Duration(milliseconds: 400);

  /// Arrival gap between onboarding key-flow lines.
  static const Duration onboardingKeylineStagger = Duration(milliseconds: 80);

  /// Arrival gap between language choices.
  static const Duration onboardingLanguageStagger = Duration(milliseconds: 40);

  /// Pause before language choices appear.
  static const Duration onboardingLanguageDelay = Duration(milliseconds: 300);

  /// One hop of onboarding artwork pixels.
  static const Duration onboardingArtHop = Duration(milliseconds: 700);

  /// Pause before the onboarding finish burst.
  static const Duration onboardingFinishDelay = Duration(milliseconds: 550);

  // Chrome and overlays.
  /// Sweep of the CTA pixel checker on hover (E15).
  static const Duration ctaShimmer = Duration(milliseconds: 1200);

  /// Circular reveal of a changed theme or accent (E14).
  static const Duration themeReveal = Duration(milliseconds: 700);

  /// Spring entrance of a dialog's icon tile (E4).
  static const Duration dialogIconPop = Duration(milliseconds: 480);

  /// Fade and shrink as a dialog closes (E4).
  static const Duration dialogExit = Duration(milliseconds: 120);

  /// Arrival gap between menu items (E5).
  static const Duration menuItemStagger = Duration(milliseconds: 18);

  /// Visible time of an ordinary toast (E6).
  static const Duration toastShort = Duration(milliseconds: 2000);

  /// Visible time of a warning or actionable toast (E6).
  static const Duration toastLong = Duration(milliseconds: 4000);

  /// Hold required for a row context menu (E8).
  static const Duration longPress = Duration(milliseconds: 520);

  // Settings, data and security.
  /// One pass of a busy API-key field scan.
  static const Duration keyScan = Duration(milliseconds: 1000);

  /// Shake of a rejected input field.
  static const Duration shakeField = Duration(milliseconds: 400);

  /// Shake of a rejected setting row.
  static const Duration shakeRow = Duration(milliseconds: 450);

  /// Arrival gap between recovery words.
  static const Duration recoveryRevealStagger = Duration(milliseconds: 45);

  /// Pause before recovery words begin appearing.
  static const Duration recoveryRevealDelay = Duration(milliseconds: 400);

  /// Pause before incorrect PIN dots clear.
  static const Duration pinWrongClear = Duration(milliseconds: 500);

  /// Pause before success pixels burst after PIN entry.
  static const Duration pinSuccessBurstDelay = Duration(milliseconds: 450);

  /// Exit transition after a correct PIN.
  static const Duration pinSuccessExit = Duration(milliseconds: 600);

  /// Number rise in a statistics tile.
  static const Duration countUp = Duration(milliseconds: 900);

  /// Growth of a provider usage bar.
  static const Duration providerBar = Duration(milliseconds: 800);

  /// Growth gap between provider usage bars.
  static const Duration providerBarStagger = Duration(milliseconds: 120);

  /// Fill transition of one chart square.
  static const Duration chartCell = Duration(milliseconds: 350);

  /// Arrival gap between chart columns.
  static const Duration chartColStagger = Duration(milliseconds: 50);

  /// Arrival gap between chart rows.
  static const Duration chartRowStagger = Duration(milliseconds: 22);

  /// One travel cycle of a live sync pixel.
  static const Duration syncTravel = Duration(milliseconds: 1800);

  /// Phase gap between sync-travel pixels.
  static const Duration syncTravelPhase = Duration(milliseconds: 600);

  /// Hold before a resolved conflict card is removed (F11).
  static const Duration conflictRemoveHold = Duration(milliseconds: 200);

  /// One turn of the live sync mark.
  static const Duration syncSpin = Duration(milliseconds: 1000);

  /// One pulse of a connected Hermes mark.
  static const Duration hermesPulse = Duration(milliseconds: 1800);

  /// Arrival gap between Hermes command help rows.
  static const Duration hermesCommandRowStagger = Duration(milliseconds: 30);

  /// One dim and bright cycle of a live sync dot (F17).
  static const Duration syncDot = Duration(milliseconds: 2400);

  /// Arrival gap between device-code characters.
  static const Duration deviceCodeStagger = Duration(milliseconds: 50);

  /// Arrival gap between project file rows.
  static const Duration projectFileStagger = Duration(milliseconds: 35);

  /// Exit of a forgotten memory row.
  static const Duration memoryForgetExit = Duration(milliseconds: 350);

  /// Rise and fade of one device-code character (F15, `.u-code-big span`).
  static const Duration deviceCodeEntrance = Duration(milliseconds: 400);

  // Easter eggs.
  /// Maximum gap between Konami sequence key presses.
  static const Duration konamiStep = Duration(milliseconds: 260);

  /// Minimum gap between repeated easter-egg effects.
  static const Duration eggDebounce = Duration(milliseconds: 3000);

  /// Window for recognizing the conversation-list wheel pull.
  static const Duration eggWheelWindow = Duration(milliseconds: 900);
}
