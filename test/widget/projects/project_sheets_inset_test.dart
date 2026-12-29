// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_picker_sheet.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

/// Regression coverage for list rows sliding under the Android system
/// navigation bar: sheet scrollables must pad by the bottom view inset,
/// because showModalBottomSheet's useSafeArea only covers top/side insets.
void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('project picker list clears the bottom system inset', (
    tester,
  ) async {
    final project = buildTestProject(id: 1, name: 'Poems');
    final (overrides: overrides, db: _) = createTestOverrides();

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(projects: [project]),
        ],
        child: MediaQuery(
          data: const MediaQueryData(
            viewPadding: EdgeInsets.only(bottom: 48),
            padding: EdgeInsets.only(bottom: 48),
          ),
          child: Scaffold(
            body: ProjectPickerSheet(
              selectedProjectId: null,
              onSelected: (_) async {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final listView = tester.widget<ListView>(find.byType(ListView));
    final padding = listView.padding!.resolve(TextDirection.ltr);
    expect(
      padding.bottom,
      greaterThanOrEqualTo(48),
      reason: 'list must not hide rows behind the system navigation bar',
    );
  });
}
