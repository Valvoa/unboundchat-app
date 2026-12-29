// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';

import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

import 'model_picker_fixtures.dart';

void main() {
  for (final variant in [
    (
      name: 'phone_light',
      form: OpenRailFormFactor.phone,
      brightness: Brightness.light,
      accent: AccentPresets.defaultSeed,
    ),
    (
      name: 'phone_dark',
      form: OpenRailFormFactor.phone,
      brightness: Brightness.dark,
      accent: AccentPresets.all[5].color,
    ),
    (
      name: 'tablet_light',
      form: OpenRailFormFactor.tablet,
      brightness: Brightness.light,
      accent: AccentPresets.all[6].color,
    ),
  ]) {
    for (final hermes in [false, true]) {
      testWidgets('picker ${variant.name} ${hermes ? 'Hermes' : 'models'}', (
        tester,
      ) async {
        await initTestPreferences();
        final setup = createTestOverrides(models: pickerModels);
        await pumpOpenRailGolden(
          tester,
          home: const PickerLaunch(),
          brightness: variant.brightness,
          formFactor: variant.form,
          accent: variant.accent,
          overrides: [
            ...setup.overrides,
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(pickerAgents),
            ),
          ],
        );
        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        if (hermes) {
          await tester.tap(find.text('Agents'));
          await tester.pumpAndSettle();
          expect(find.text('Home agent'), findsOneWidget);
          expect(find.text('Garden agent'), findsOneWidget);
          expect(find.text('Hermes · Offline'), findsOneWidget);
        } else {
          expect(find.text(testModelClaude35.name), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/picker_${hermes ? 'hermes' : 'models'}_${variant.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await setup.db.close();
      });
    }
  }
}
