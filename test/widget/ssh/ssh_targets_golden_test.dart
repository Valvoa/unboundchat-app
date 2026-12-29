// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/ssh/presentation/ssh_targets_screen.dart';
import 'package:unboundchat/features/ssh/domain/ssh_target_definition.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

const _targets = [
  SshTargetDefinition(
    id: '00000000-0000-0000-0000-000000000001',
    label: 'studio',
    host: 'studio.local',
    port: 22,
    username: 'marko',
    authentication: 'key',
    hostKeyType: 'ed25519',
    hostKeyFingerprint: 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
  ),
  SshTargetDefinition(
    id: '00000000-0000-0000-0000-000000000002',
    label: 'vps-fra',
    host: '203.0.113.14',
    port: 22,
    username: 'deploy',
    authentication: 'key',
    hostKeyType: 'ed25519',
    hostKeyFingerprint: 'SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
  ),
];

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('SSH targets ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: SshTargetsScreen(loadTargets: () async => []),
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/ssh_targets_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
      testWidgets('SSH editor ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          tickerModeEnabled: true,
          home: SshTargetsScreen(loadTargets: () async => []),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Add SSH target'));
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/ssh_editor_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
      testWidgets('SSH list ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: SshTargetsScreen(loadTargets: () async => _targets),
        );
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/ssh_list_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }

  testWidgets(
    'SSH editor uses an app dialog with key input and host port row',
    (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        tickerModeEnabled: true,
        home: SshTargetsScreen(loadTargets: () async => []),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Add SSH target'));
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsOneWidget);
      expect(find.byType(KeyField), findsOneWidget);
    },
  );
}
