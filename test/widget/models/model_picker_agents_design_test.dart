// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/models/presentation/providers/picker_agent_prefs.dart';

import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

import 'model_picker_fixtures.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final form in [OpenRailFormFactor.phone, OpenRailFormFactor.tablet]) {
      for (final scene in ['all', 'favorites', 'rename']) {
        testWidgets(
          'agents in the picker: $scene ${brightness.name} ${form.name}',
          (tester) async {
            await initTestPreferences();
            final setup = createTestOverrides(models: pickerModels);
            final first = pickerAgents.agents.first.engine.gatewayId;
            final second = pickerAgents.agents[1].engine.gatewayId;
            await pumpOpenRailGolden(
              tester,
              home: const PickerLaunch(),
              brightness: brightness,
              formFactor: form,
              accent: AccentPresets.all[5].color,
              overrides: [
                ...setup.overrides,
                chatEngineCatalogProvider.overrideWith(
                  (_) => Stream.value(pickerAgents),
                ),
                pickerRecentAgentsProvider.overrideWithValue([second]),
              ],
            );
            await tester.tap(find.text('Open picker'));
            await tester.pumpAndSettle();
            await tester.tap(
              find.byKey(ValueKey('engine-agent-favorite-$first')),
            );
            await tester.pumpAndSettle(const Duration(seconds: 2));
            if (scene == 'favorites') {
              await tester.tap(find.text('Favorites'));
              await tester.pumpAndSettle();
            }
            if (scene == 'rename') {
              await tester.tap(
                find.byKey(ValueKey('engine-agent-rename-$first')),
              );
              await tester.pumpAndSettle();
            }
            expect(tester.takeException(), isNull);
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/picker_agents_${scene}_${brightness.name}_${form.name}.png',
              ),
            );
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await setup.db.close();
          },
        );
      }
    }
  }
}
