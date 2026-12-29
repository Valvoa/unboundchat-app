// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_settings_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';

void main() {
  final cases = [
    for (final language in ['en', 'de', 'ar'])
      for (final scale in [1.0, 2.0])
        for (final width in [320, 360, 375, 393, 412, 430, 768])
          (language, scale, width),
    ('es', 1.0, 430),
    ('uk', 2.0, 320),
  ];
  for (final (language, scale, width) in cases) {
    testWidgets('model settings pills fit $language $width dp at $scale', (
      tester,
    ) async {
      await initTestPreferences();
      await pumpOpenRailGolden(
        tester,
        brightness: Brightness.light,
        locale: Locale(language),
        textDirection: language == 'ar' ? TextDirection.rtl : TextDirection.ltr,
        textScale: scale,
        home: const Scaffold(),
      );
      tester.view.physicalSize = Size(width.toDouble(), 720);
      await tester.pumpAndSettle();
      unawaited(
        showAppSheet<void>(
          context: tester.element(find.byType(Scaffold)),
          isScrollControlled: true,
          useSafeArea: true,
          builder: (_) => const ModelSettingsSheet(model: testModelGpt4o),
        ),
      );
      await tester.pumpAndSettle();
      final strings = AppLocalizations.of(
        tester.element(find.byType(ModelSettingsSheet)),
      )!;
      Finder action(String label) => find.byWidgetPredicate(
        (widget) => widget is Interactive && widget.semanticLabel == label,
      );
      Future<void> checkVisible(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        final rect = tester.getRect(target);
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(width));
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.bottom, lessThanOrEqualTo(720));
      }

      await checkVisible(action(strings.loadPreset));
      await checkVisible(action(strings.saveAsPreset));
      for (final label in [strings.focused, strings.creative]) {
        await checkVisible(find.text(label).first);
      }
      final presets = {
        strings.temperaturePrecise: 0.0,
        strings.temperatureBalanced: 0.7,
        strings.temperatureCreative: 1.5,
      };
      for (final preset in presets.entries) {
        final button = action(preset.key);
        await checkVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(tester.widget<Slider>(find.byType(Slider)).value, preset.value);
        for (final label in presets.keys) {
          expect(
            tester.widget<Interactive>(action(label)).active,
            label == preset.key,
          );
        }
      }
      for (final capability in [
        strings.modelCapabilityImages,
        strings.modelCapabilityAudio,
        strings.modelCapabilityDocuments,
        strings.modelCapabilityTools,
      ]) {
        final choices = [
          for (final option in [
            strings.modelCapabilityAuto,
            strings.modelCapabilityOn,
            strings.off,
          ])
            action(strings.modelCapabilityOptionSemantics(capability, option)),
        ];
        if (language == 'es') {
          final centers = [
            find.text(capability),
            ...choices,
          ].map((item) => tester.getCenter(item).dy);
          expect(centers.toSet(), hasLength(1), reason: capability);
        }
        for (final choice in choices) {
          await checkVisible(choice);
        }
      }
      final advanced = action(strings.advancedSettings);
      await checkVisible(advanced);
      expect(find.text(strings.topP), findsNothing);
      await tester.tap(advanced);
      await tester.pumpAndSettle();
      expect(find.text(strings.topP), findsOneWidget);
    });
  }
}
