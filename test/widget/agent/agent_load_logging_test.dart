// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_controls_provider.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_signed_in_sites_card.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

void main() {
  testWidgets('failed signed-in sites log without exposing the cause text', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          agentBrowserSignedInSitesProvider.overrideWith(
            (_) async => throw StateError('private-canary'),
          ),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(child: RuntimeSignedInSitesCard()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    logs.expectFailure(
      event: 'ui.render_section.degraded',
      source: 'runtime_signed_in_sites_card',
      type: 'StateError',
    );
    expect(find.textContaining('private-canary'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
