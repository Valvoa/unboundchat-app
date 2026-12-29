// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/revisions/data/providers/revision_compare_provider.dart';
import 'package:unboundchat/features/revisions/presentation/widgets/revision_compare_sheet.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';

void main() {
  testWidgets('failed revision list logs before showing its fallback', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    const target = RevisionCompareTarget.projectFile(
      projectId: 1,
      fileId: 2,
      displayName: 'private-canary',
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          revisionSummariesProvider(
            target,
          ).overrideWith((_) async => throw StateError('private-canary')),
        ],
        child: const Scaffold(body: RevisionCompareSheet(target: target)),
      ),
    );
    await tester.pumpAndSettle();
    logs.expectFailure(
      event: 'ui.render_section.degraded',
      source: 'revision_compare_sheet',
      type: 'StateError',
    );
    expect(tester.takeException(), isNull);
  });
}
