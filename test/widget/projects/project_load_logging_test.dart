// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_picker_sheet.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

void main() {
  testWidgets('failed project list logs and keeps the error label', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          projectsProvider.overrideWith(
            (_) => Stream.error(StateError('private-canary')),
          ),
        ],
        child: Scaffold(
          body: ProjectPickerSheet(
            selectedProjectId: null,
            onSelected: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    logs.expectFailure(
      event: 'ui.render_section.degraded',
      source: 'project_picker_sheet',
      type: 'StateError',
    );
    expect(find.text('private-canary'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
