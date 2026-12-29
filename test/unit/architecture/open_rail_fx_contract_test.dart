// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';

void main() {
  test('decorative one-shot motion is bounded', () {
    const longest = Duration(milliseconds: 1800);
    const oneShots = <String, Duration>{
      'logoDraw': AppMotionFx.logoDraw,
      'logoPopDelay': AppMotionFx.logoPopDelay,
      'logoPopStagger': AppMotionFx.logoPopStagger,
      'logoPop': AppMotionFx.logoPop,
      'logoFloatPhase': AppMotionFx.logoFloatPhase,
      'logoHop': AppMotionFx.logoHop,
      'logoHopStagger': AppMotionFx.logoHopStagger,
      'logoScatter': AppMotionFx.logoScatter,
      'logoScatterHold': AppMotionFx.logoScatterHold,
      'logoLongPress': AppMotionFx.logoLongPress,
      'railSpark': AppMotionFx.railSpark,
      'railSparkDelay': AppMotionFx.railSparkDelay,
      'burst': AppMotionFx.burst,
      'trail': AppMotionFx.trail,
      'trailJitter': AppMotionFx.trailJitter,
      'trailStagger': AppMotionFx.trailStagger,
      'rain': AppMotionFx.rain,
      'rainSpawnWindow': AppMotionFx.rainSpawnWindow,
      'waitHopStagger': AppMotionFx.waitHopStagger,
      'wordFade': AppMotionFx.wordFade,
      'codeLineReveal': AppMotionFx.codeLineReveal,
      'codeLineStagger': AppMotionFx.codeLineStagger,
      'imageDissolve': AppMotionFx.imageDissolve,
      'pillWipe': AppMotionFx.pillWipe,
      'pillFlash': AppMotionFx.pillFlash,
      'copyRevert': AppMotionFx.copyRevert,
      'greetingChar': AppMotionFx.greetingChar,
      'greetingCharStagger': AppMotionFx.greetingCharStagger,
      'greetingSubtitleDelay': AppMotionFx.greetingSubtitleDelay,
      'sendPlaceholderDelay': AppMotionFx.sendPlaceholderDelay,
      'sendTrailDelay': AppMotionFx.sendTrailDelay,
      'modelTrailDelayPhone': AppMotionFx.modelTrailDelayPhone,
      'modelTrailDelaySplit': AppMotionFx.modelTrailDelaySplit,
      'starPop': AppMotionFx.starPop,
      'voiceTick': AppMotionFx.voiceTick,
      'voiceBarTransition': AppMotionFx.voiceBarTransition,
      'onboardingPage': AppMotionFx.onboardingPage,
      'onboardingHero': AppMotionFx.onboardingHero,
      'onboardingHeroStagger': AppMotionFx.onboardingHeroStagger,
      'onboardingHeroDelay': AppMotionFx.onboardingHeroDelay,
      'onboardingBody': AppMotionFx.onboardingBody,
      'onboardingBodyDelay': AppMotionFx.onboardingBodyDelay,
      'onboardingBenefitStagger': AppMotionFx.onboardingBenefitStagger,
      'onboardingBenefitDelay': AppMotionFx.onboardingBenefitDelay,
      'onboardingTileStagger': AppMotionFx.onboardingTileStagger,
      'onboardingTileDelay': AppMotionFx.onboardingTileDelay,
      'onboardingKeylineDelay': AppMotionFx.onboardingKeylineDelay,
      'onboardingKeylineStagger': AppMotionFx.onboardingKeylineStagger,
      'onboardingLanguageStagger': AppMotionFx.onboardingLanguageStagger,
      'onboardingLanguageDelay': AppMotionFx.onboardingLanguageDelay,
      'onboardingArtHop': AppMotionFx.onboardingArtHop,
      'onboardingFinishDelay': AppMotionFx.onboardingFinishDelay,
      'ctaShimmer': AppMotionFx.ctaShimmer,
      'themeReveal': AppMotionFx.themeReveal,
      'dialogIconPop': AppMotionFx.dialogIconPop,
      'dialogExit': AppMotionFx.dialogExit,
      'menuItemStagger': AppMotionFx.menuItemStagger,
      'longPress': AppMotionFx.longPress,
      'shakeField': AppMotionFx.shakeField,
      'shakeRow': AppMotionFx.shakeRow,
      'recoveryRevealStagger': AppMotionFx.recoveryRevealStagger,
      'recoveryRevealDelay': AppMotionFx.recoveryRevealDelay,
      'pinWrongClear': AppMotionFx.pinWrongClear,
      'pinSuccessBurstDelay': AppMotionFx.pinSuccessBurstDelay,
      'pinSuccessExit': AppMotionFx.pinSuccessExit,
      'countUp': AppMotionFx.countUp,
      'providerBar': AppMotionFx.providerBar,
      'providerBarStagger': AppMotionFx.providerBarStagger,
      'chartCell': AppMotionFx.chartCell,
      'chartColStagger': AppMotionFx.chartColStagger,
      'chartRowStagger': AppMotionFx.chartRowStagger,
      'syncTravelPhase': AppMotionFx.syncTravelPhase,
      'conflictRemoveHold': AppMotionFx.conflictRemoveHold,
      'deviceCodeStagger': AppMotionFx.deviceCodeStagger,
      'deviceCodeEntrance': AppMotionFx.deviceCodeEntrance,
      'projectFileStagger': AppMotionFx.projectFileStagger,
      'hermesCommandRowStagger': AppMotionFx.hermesCommandRowStagger,
      'memoryForgetExit': AppMotionFx.memoryForgetExit,
      'konamiStep': AppMotionFx.konamiStep,
      'eggWheelWindow': AppMotionFx.eggWheelWindow,
    };
    const loops = <String>{
      'logoFloat',
      'logoFloatIntroDelay',
      'openCornerFloat',
      'waitHop',
      'stopRing',
      'cursorBlink',
      'cursorSpark',
      'readAloudBar',
      'keyScan',
      'syncTravel',
      'syncSpin',
      'hermesPulse',
      'syncDot',
      'toastShort',
      'toastLong',
      'eggDebounce',
    };
    final source = File('lib/core/config/motion.dart').readAsStringSync();
    final fxSource = source.split('abstract final class AppMotionFx {').last;
    final declared = RegExp(
      r'static const Duration (\w+)',
    ).allMatches(fxSource).map((match) => match.group(1)!).toSet();
    expect(oneShots.keys.toSet().intersection(loops), isEmpty);
    expect(declared, oneShots.keys.toSet().union(loops));
    for (final entry in oneShots.entries) {
      expect(
        entry.value <= longest,
        isTrue,
        reason: '${entry.key} exceeds the FX cap',
      );
    }
  });

  test('visual FX layers cannot intercept input', () {
    for (final name in [
      'pixel_fx_host.dart',
      'theme_reveal.dart',
      'pixel_field.dart',
      'open_corner.dart',
    ]) {
      expect(
        File('lib/shared/widgets/open_rail/$name').readAsStringSync(),
        contains('IgnorePointer('),
      );
    }
  });

  test('ticker and controller owners state reduced-motion policy', () {
    for (final entity in Directory('lib/shared/widgets/open_rail').listSync()) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final source = entity.readAsStringSync();
      if (source.contains('createTicker(') ||
          source.contains('AnimationController(')) {
        expect(
          source,
          contains('AppMotion.reduce(context)'),
          reason: entity.path,
        );
      }
    }
  });

  test('feature widgets only request particles from the shared host', () {
    for (final entity in Directory('lib/features').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final source = entity.readAsStringSync();
      expect(source, isNot(contains('PixelFxParticle(')), reason: entity.path);
      expect(source, isNot(contains('UbLogoPainter(')), reason: entity.path);
      expect(source, isNot(contains('_FxPainter(')), reason: entity.path);
    }
  });
}
