// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/theme_reveal.dart';

import '../../../helpers/silent_error_log_capture.dart';

void main() {
  testWidgets(
    'capture failure logs, applies the theme, and releases ownership',
    (tester) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      var applied = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: ThemeRevealHost(
            debugCapture: () async => throw StateError('private-canary'),
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => ThemeReveal.run(
                    context,
                    tapGlobal: Offset.zero,
                    apply: () => applied++,
                  ),
                  child: const Text('Change'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(applied, 1);
      expect(ThemeReveal.isCapturing, isFalse);
      expect(find.byKey(const ValueKey('themeRevealOverlay')), findsNothing);
      logs.expectFailure(
        event: 'ui.theme_capture.degraded',
        source: 'theme_reveal',
        code: 'theme_capture_failed',
        type: 'StateError',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
