// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_editor_dialog.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_picker_sheet.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

/// The legacy Files sheet is gone: a project's files open its runtime Files
/// tab, covered by runtime_projects_golden_test.dart.
enum _Surface { editor, picker }

final _project = buildTestProject(id: 7, name: 'Client launch');
final _projects = [
  _project,
  buildTestProject(id: 8, name: 'Research notebook'),
];

Widget _host(_Surface surface, {Project? project}) => Scaffold(
  body: Builder(
    builder: (context) => TextButton(
      onPressed: () {
        switch (surface) {
          case _Surface.editor:
            showProjectEditor(context, project: project ?? _project);
          case _Surface.picker:
            ProjectPickerSheet.show(
              context: context,
              selectedProjectId: _project.id,
              conversationTitle: project == null
                  ? 'Client kickoff'
                  : 'بداية العميل',
              onSelected: (_) async {},
            );
        }
      },
      child: const Opacity(opacity: 0, child: Text('open')),
    ),
  ),
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  for (final surface in _Surface.values) {
    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        testWidgets(
          '${surface.name} ${brightness.name} ${formFactor.name} golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              tickerModeEnabled: true,
              overrides: [
                ...streamOverrides(projects: _projects, settled: true),
              ],
              home: _host(surface),
            );
            await tester.tap(find.text('open'));
            await tester.pumpAndSettle();
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/project_${surface.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
    testWidgets('${surface.name} RTL mobile golden', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...streamOverrides(
              projects: [
                buildTestProject(id: 7, name: 'إطلاق العميل'),
                buildTestProject(id: 8, name: 'دفتر البحث'),
              ],
              settled: true,
            ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: const Locale('ar'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: AppTheme.fromSeed(
              AccentPresets.defaultSeed,
              Brightness.light,
            ),
            home: _host(
              surface,
              project: buildTestProject(id: 7, name: 'إطلاق العميل'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile(
          'goldens/project_${surface.name}_light_mobile_rtl.png',
        ),
      );
    });
  }
}
