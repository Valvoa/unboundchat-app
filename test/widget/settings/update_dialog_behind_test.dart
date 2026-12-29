// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  for (final locale in ['en', 'ru']) {
    for (final play in [true, false]) {
      for (final count in <int?>[1, 3, 5, 21, 22, null, 0, -1]) {
        testWidgets('$locale behind=$count play=$play', (tester) async {
          final snapshot = UpdateState(
            lastResult: UpdateCheckResult.available(
              updateInfo: UpdateInfo.fromLegacyAndroidJson({
                'version': '1.5.180',
                'build_number': 565,
                'download_url': 'https://unboundchat.net/download',
              }),
              currentVersion: '1.5.179',
              currentBuildNumber: 560,
              latestBuildCode: count == null ? null : 560 + count,
              playAction: play ? PlayUpdateAction.flexible : null,
            ),
          );
          await tester.pumpWidget(
            createTestApp(
              locale: Locale(locale),
              overrides: [
                updateNotifierProvider.overrideWith(
                  () => _SnapshotNotifier(snapshot),
                ),
              ],
              child: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () => showUpdateDialog(context, ref),
                  child: const Text('Open'),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();

          final String expected;
          if (count == null || count < 1) {
            expected = locale == 'en'
                ? 'Current version: 1.5.179'
                : 'Текущая версия: 1.5.179';
          } else if (locale == 'en') {
            expected =
                'Current version: 1.5.179 · '
                '$count ${count == 1 ? 'version' : 'versions'} behind';
          } else {
            final form = switch (count) {
              1 => 'на 1 версию',
              3 => 'на 3 версии',
              5 => 'на 5 версий',
              21 => 'на 21 версию',
              22 => 'на 22 версии',
              _ => throw StateError('Unexpected test count'),
            };
            expected = 'Текущая версия: 1.5.179 · отстаёт $form';
          }
          expect(find.text(expected), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    }
  }

  for (final playAction in [null, PlayUpdateAction.restart]) {
    testWidgets('preserves forced/restart message for $playAction', (
      tester,
    ) async {
      final snapshot = UpdateState(
        lastResult: UpdateCheckResult.available(
          updateInfo: UpdateInfo.fromLegacyAndroidJson({
            'version': '1.5.180',
            'build_number': 565,
            'download_url': 'https://unboundchat.net/download',
          }),
          currentVersion: '1.5.179',
          currentBuildNumber: 560,
          latestBuildCode: 565,
          playAction: playAction,
          isForced: true,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            updateNotifierProvider.overrideWith(
              () => _SnapshotNotifier(snapshot),
            ),
          ],
          child: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () => showUpdateDialog(context, ref),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(find.text('Open')))!;
      expect(
        find.text(
          playAction == PlayUpdateAction.restart
              ? l10n.restartToUpdate
              : l10n.requiredUpdateMessage('1.5.180'),
        ),
        findsWidgets,
      );
      expect(find.textContaining('versions behind'), findsNothing);
    });
  }
}

class _SnapshotNotifier extends UpdateNotifier {
  _SnapshotNotifier(this.snapshot);
  final UpdateState snapshot;

  @override
  UpdateState build() => snapshot;
}
