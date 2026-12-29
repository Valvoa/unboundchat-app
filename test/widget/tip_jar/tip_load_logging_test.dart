// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/tip_jar/presentation/screens/tip_jar_sheet.dart';
import 'package:unboundchat/features/tip_jar/presentation/providers/tip_jar_providers.dart';
import 'package:unboundchat/features/tip_jar/data/tip_jar_repository.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

void main() {
  for (final unavailable in [false, true]) {
    testWidgets('tip products ${unavailable ? 'unavailable' : 'failed'} logs', (
      tester,
    ) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            tipProductsProvider.overrideWith(
              (_) async => throw (unavailable
                  ? const TipJarUnavailableException()
                  : StateError('private-canary')),
            ),
          ],
          child: const Scaffold(body: TipJarSheet()),
        ),
      );
      await tester.pumpAndSettle();
      logs.expectFailure(
        event: 'ui.render_section.degraded',
        source: 'tip_jar_sheet',
      );
      expect(find.textContaining('private-canary'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
