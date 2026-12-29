// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_conflicts_screen.dart';

import '../../helpers/design_golden_harness.dart';

class _MockController extends Mock implements SettingsSyncController {}

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final factor in DesignGoldenFormFactor.values) {
    for (final brightness in Brightness.values) {
      for (final hasConflict in [false, true]) {
        final size = factor == DesignGoldenFormFactor.mobile
            ? 'phone'
            : 'desktop';
        final mode = brightness == Brightness.light ? 'light' : 'dark';
        final state = hasConflict ? 'list' : 'empty';
        testWidgets('sync conflicts $state $size $mode golden', (tester) async {
          prepareDesignGoldenViewport(tester, factor);
          final controller = _MockController();
          when(() => controller.getAllConflicts()).thenAnswer(
            (_) async => hasConflict
                ? [
                    SettingsSyncConflict(
                      id: 1,
                      entityType: 'conversation',
                      localId: 1,
                      localTitle: 'Local title',
                      remoteTitle: 'Cloud title',
                      localUpdatedAt: DateTime(2026, 9, 28),
                      remoteUpdatedAt: DateTime(2026, 9, 27),
                      hasConflictCopy: true,
                    ),
                  ]
                : [],
          );
          final overrides = <Override>[
            settingsSyncControllerProvider.overrideWithValue(controller),
          ];
          await pumpDesignGolden(
            tester,
            home: const SyncConflictsScreen(),
            brightness: brightness,
            formFactor: factor,
            overrides: overrides,
          );
          await expectLater(
            find.byType(SyncConflictsScreen),
            matchesGoldenFile(
              'goldens/sync_conflicts_${state}_${mode}_$size.png',
            ),
          );
        });
      }
    }
  }
}
