// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/log_settings_screen.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('shows the disabled notice only when logging is off', (
    tester,
  ) async {
    Future<void> pumpViewer({required bool loggingEnabled}) async {
      await tester.pumpWidget(
        createTestApp(
          child: LogViewerSheet(
            logContent: '[2026-07-26 12:00:00.000] ERROR   [SYNC] test entry',
            loggingEnabled: loggingEnabled,
            onShare: () {},
          ),
          overrides: const [],
        ),
      );
      await tester.pump();
    }

    await pumpViewer(loggingEnabled: false);
    expect(
      find.byKey(const ValueKey('log-viewer-logging-disabled-notice')),
      findsOneWidget,
    );
    expect(find.text('Logging is off. Only errors are saved.'), findsOneWidget);

    await pumpViewer(loggingEnabled: true);
    expect(
      find.byKey(const ValueKey('log-viewer-logging-disabled-notice')),
      findsNothing,
    );
    expect(find.text('Logging is off. Only errors are saved.'), findsNothing);
  });
}
