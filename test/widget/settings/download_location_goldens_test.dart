// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/download_location_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/widgets/download_location_controls.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _Location extends DownloadLocationNotifier {
  _Location(this.initial);
  final DownloadLocation initial;
  @override
  Future<DownloadLocation> build() async => initial;
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  const scenarios = {
    'default': DownloadLocation(),
    'custom': DownloadLocation(
      customPath: '/home/example/Downloads/Research/UnboundChat',
    ),
    'ask': DownloadLocation(
      customPath: '/home/example/Downloads/Research/UnboundChat',
      askEveryTime: true,
    ),
    'error': DownloadLocation(
      customPath: '/home/example/Downloads/Research/UnboundChat',
    ),
  };
  for (final brightness in Brightness.values) {
    for (final scenario in scenarios.entries) {
      testWidgets(
        'download ${scenario.key} ${brightness.name}',
        (tester) async {
          prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.desktop);
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          late WidgetRef downloadRef;
          await pumpDesignGolden(
            tester,
            tickerModeEnabled: true,
            brightness: brightness,
            formFactor: DesignGoldenFormFactor.desktop,
            overrides: [
              ...overrides,
              ...streamOverrides(settled: true),
              downloadDefaultPathProvider.overrideWith(
                (_) async => '/home/example/Downloads/UnboundChat',
              ),
              downloadLocationProvider.overrideWith(
                () => _Location(scenario.value),
              ),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              syncUnlockStateProvider.overrideWithValue(
                const SyncUnlockState.setupRequired(),
              ),
            ],
            home: Consumer(
              builder: (context, ref, _) {
                downloadRef = ref;
                return const DesktopSettingsShell(
                  initialCategory: SettingsCategory.data,
                );
              },
            ),
          );
          final container = ProviderScope.containerOf(
            tester.element(find.byType(DownloadLocationControls)),
          );
          await tester.runAsync(() async {
            await container.read(downloadLocationProvider.future);
            await container.read(downloadDefaultPathProvider.future);
          });
          await tester.pump();
          await tester.pump();
          expect(
            find.text(
              scenario.value.customPath ??
                  '/home/example/Downloads/UnboundChat',
            ),
            findsOneWidget,
          );
          expect(
            find.text('Reset to Default'),
            scenario.value.customPath == null ? findsNothing : findsOneWidget,
          );
          expect(find.text('Save downloads to'), findsOneWidget);
          expect(find.text('Ask where to save each time'), findsOneWidget);
          if (scenario.key == 'error') {
            showDownloadLocationError(
              tester.element(find.byType(DownloadLocationControls)),
              downloadRef,
              const DownloadDestinationException(unknown: false),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
          }
          await expectLater(
            find.byType(DesktopSettingsShell),
            matchesGoldenFile(
              'goldens/download_location_${scenario.key}_${brightness.name}.png',
            ),
          );
        },
        variant: TargetPlatformVariant.only(TargetPlatform.linux),
      );
    }
  }
}
