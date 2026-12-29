// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/folders/presentation/providers/folder_provider.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/chat_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('Agent row remains available while old settings load', (
    tester,
  ) async {
    await initTestPreferences();
    final preferences = await SharedPreferences.getInstance();
    final load = Completer<SharedPreferences>();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          foldersProvider.overrideWith((ref) => Stream.value([])),
          projectsProvider.overrideWith((ref) => Stream.value([])),
          localDataSharedPreferencesProvider.overrideWith(
            (ref, identity) => load.future,
          ),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(child: ChatSection()),
        ),
      ),
    );
    await tester.pump();
    final row = find.byWidgetPredicate(
      (widget) => widget is SettingsRow && widget.title == 'Agent',
    );
    expect(row, findsOneWidget);
    expect(tester.widget<SettingsRow>(row).onTap, isNotNull);

    load.complete(preferences);
    await tester.pump();
    expect(tester.widget<SettingsRow>(row).onTap, isNotNull);
    expect(tester.takeException(), isNull);

    // The Assistant hub observes live system prompts. Unmount while fake time
    // can still advance so Drift's deferred query cleanup finishes before
    // Flutter checks timers and the database teardown waits for those queries.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });
}
