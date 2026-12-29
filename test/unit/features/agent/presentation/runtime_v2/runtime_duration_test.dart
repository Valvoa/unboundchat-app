// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_feed.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_rows.dart';
import '../../../../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  testWidgets('a finished sub-second step never says 0s', (tester) async {
    final call = RuntimeToolCallView(
      toolCallId: 'read',
      toolName: 'read_file',
      family: RuntimeToolFamily.fileRead,
      arguments: const {'path': 'notes.txt'},
      argumentsJson: '{"path":"notes.txt"}',
      status: RuntimeActivityStatus.done,
      startedAt: DateTime(2026, 10, 11),
      duration: const Duration(milliseconds: 350),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: RuntimeActivityList(
            items: [
              RuntimeToolActivityItem(
                key: 'read',
                family: RuntimeToolFamily.fileRead,
                calls: [call],
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.text('<1s'), findsOneWidget);
    expect(find.text('0s'), findsNothing);
  });

  test('sub-second work is shown as less than a second', () {
    expect(
      runtimeWorkedForLabel(
        AppLocalizationsEn(),
        elapsed: const Duration(milliseconds: 350),
        steps: 1,
      ),
      'Worked for <1s · 1 step',
    );
  });
}
