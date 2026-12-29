// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('update dialog actions wrap and remain tappable on phones', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320 * 2, 640 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final updateState = UpdateState(
      lastResult: UpdateCheckResult.available(
        updateInfo: UpdateInfo.fromLegacyAndroidJson({
          'version': '1.2.0',
          'build_number': 42,
          'download_url': 'https://example.com/UnboundChat-1.2.0-Setup.exe',
          'release_notes':
              '- Fixed mobile update prompts\n'
              '- Improved dialog button layout\n'
              '- Preserved update actions on small screens',
        }),
        currentVersion: '1.1.0',
        currentBuildNumber: 41,
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          updateNotifierProvider.overrideWith(
            () => _TestUpdateNotifier(updateState),
          ),
        ],
        child: Consumer(
          builder: (context, ref, _) => ElevatedButton(
            onPressed: () => showUpdateDialog(context, ref),
            child: const Text('Show update'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show update'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);

    for (final label in <String>[
      'Skip This Version',
      'Remind Me Later',
      'Download & Install',
    ]) {
      final buttonText = find.text(label);
      expect(buttonText, findsOneWidget);
      final rect = tester.getRect(buttonText);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(320));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(640));
    }

    await tester.tap(find.text('Remind Me Later'));
    await tester.pumpAndSettle();

    expect(find.text('Remind Me Later'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _TestUpdateNotifier extends UpdateNotifier {
  _TestUpdateNotifier(this._initialState);

  final UpdateState _initialState;

  @override
  UpdateState build() => _initialState;
}
