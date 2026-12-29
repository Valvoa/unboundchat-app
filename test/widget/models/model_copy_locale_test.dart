// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_settings_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

// Model screens copy that used to be hardcoded English, rendered in German.

Finder _interactiveLabelled(String label) =>
    find.byWidgetPredicate((w) => w is Interactive && w.semanticLabel == label);

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('model selection controls have localized labels', (tester) async {
    // A phone layout owns the custom top bar with these controls.
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: overrides,
        child: const ModelSelectionScreen(),
      ),
    );
    await tester.pumpAndSettle();

    expect(_interactiveLabelled(l10n.back), findsOneWidget);
    expect(_interactiveLabelled(l10n.refresh), findsOneWidget);
    expect(_interactiveLabelled(l10n.modelFavoriteToggle), findsWidgets);
    expect(_interactiveLabelled('Favorite'), findsNothing);
  });

  testWidgets('context message limit copy is localized', (tester) async {
    tester.view.physicalSize = const Size(1600, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: overrides,
        child: const Scaffold(
          body: ModelSettingsSheet(model: testModelGpt4o, asPane: true),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.contextMessages), findsOneWidget);
    expect(find.text(l10n.contextMessagesHelper), findsOneWidget);
    expect(find.text('Context Messages'), findsNothing);
  });
}
