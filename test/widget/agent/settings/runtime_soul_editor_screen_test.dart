// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_editor_screen.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';
import 'runtime_settings_test_support.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  setUp(() async => initTestPreferences());

  /// Pumps a launcher so the editor is a pushed route that can be popped.
  Future<void> pumpEditor(
    WidgetTester tester,
    FakeRuntimeSoulStore store,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: <Override>[...overrides, soulStore(store)],
        child: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => const RuntimeSoulEditorScreen(),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  TextButton saveButton(WidgetTester tester) =>
      tester.widget<TextButton>(find.byKey(RuntimeSoulEditorScreen.saveKey));

  testWidgets('loads the stored identity; Save waits for an edit', (
    tester,
  ) async {
    final store = FakeRuntimeSoulStore(text: 'You are Ada.', revision: 3);
    await pumpEditor(tester, store);

    expect(find.text('You are Ada.'), findsOneWidget);
    expect(saveButton(tester).onPressed, isNull);
    expect(find.byKey(RuntimeSoulEditorScreen.useBuiltInKey), findsOneWidget);

    await tester.enterText(
      find.byKey(RuntimeSoulEditorScreen.fieldKey),
      'You are Grace.',
    );
    await tester.pump();
    expect(saveButton(tester).onPressed, isNotNull);

    await tester.tap(find.byKey(RuntimeSoulEditorScreen.saveKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // The save names the revision the edit started from.
    expect(store.calls, ['read', 'save:3']);
    expect(store.text, 'You are Grace.');
    expect(find.text('Agent identity saved'), findsOneWidget);
    expect(saveButton(tester).onPressed, isNull);
  });

  testWidgets('oversized UTF8 identity retains draft and logs size refusal', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final store = FakeRuntimeSoulStore(text: 'Original');
    await pumpEditor(tester, store);
    final draft = 'é' * (1024 * 1024 ~/ 2) + 'x';
    final field = tester.widget<TextField>(
      find.byKey(RuntimeSoulEditorScreen.fieldKey),
    );
    field.controller!.text = 'small draft';
    await tester.pump();
    final save = saveButton(tester).onPressed!;
    // Run persistence without laying out a megabyte of editable text. Save
    // reads the same controller as a paste followed by a user tap.
    await tester.runAsync(() async {
      try {
        field.controller!.text = draft;
        save();
        await Future<void>.delayed(Duration.zero);
        expect(store.calls, ['read']);
        expect(store.text, 'Original');
        expect(field.controller!.text, draft);
      } finally {
        field.controller!.text = 'small draft';
      }
    });
    await tester.pump();
    expect(saveButton(tester).onPressed, isNotNull);
    expect(
      find.text("Couldn't save the agent identity. Try again."),
      findsOneWidget,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_settings_soul_save.failed'),
          contains('errorCode=workspace_too_large'),
          contains('errorRuntimeType='),
        ),
      ),
    );
  });

  testWidgets('without a file the field is empty and offers no reset', (
    tester,
  ) async {
    final store = FakeRuntimeSoulStore();
    await pumpEditor(tester, store);

    final field = tester.widget<TextField>(
      find.byKey(RuntimeSoulEditorScreen.fieldKey),
    );
    expect(field.controller!.text, isEmpty);
    expect(find.textContaining('For example: You are calm'), findsOneWidget);
    expect(find.byKey(RuntimeSoulEditorScreen.useBuiltInKey), findsNothing);
  });

  testWidgets('a conflicting save keeps the edit and says why', (tester) async {
    final store = FakeRuntimeSoulStore(text: 'Old', revision: 2)
      ..conflictOnSave = true;
    await pumpEditor(tester, store);

    await tester.enterText(find.byKey(RuntimeSoulEditorScreen.fieldKey), 'New');
    await tester.pump();
    await tester.tap(find.byKey(RuntimeSoulEditorScreen.saveKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      find.text(
        'The agent identity was changed somewhere else. Open it again to see the latest version.',
      ),
      findsOneWidget,
    );
    expect(store.text, 'Old');
    expect(saveButton(tester).onPressed, isNotNull);
  });

  testWidgets('Use built-in identity asks, then removes the file', (
    tester,
  ) async {
    final store = FakeRuntimeSoulStore(text: 'You are Ada.');
    await pumpEditor(tester, store);

    await tester.tap(find.byKey(RuntimeSoulEditorScreen.useBuiltInKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Use the built-in identity?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(store.calls, ['read']);

    await tester.tap(find.byKey(RuntimeSoulEditorScreen.useBuiltInKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Remove custom identity'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(store.calls, ['read', 'save:1', 'clear']);
    expect(store.text, isNull);
    expect(find.text('You are Ada.'), findsNothing);
    expect(find.byKey(RuntimeSoulEditorScreen.useBuiltInKey), findsNothing);
  });

  testWidgets('reset refuses a concurrent update and keeps the draft', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final store = FakeRuntimeSoulStore(text: 'Original');
    await pumpEditor(tester, store);
    await tester.enterText(
      find.byKey(RuntimeSoulEditorScreen.fieldKey),
      'Draft',
    );
    await tester.pump();
    store.conflictOnSave = true;
    store.text = 'Other writer';
    await tester.ensureVisible(
      find.byKey(RuntimeSoulEditorScreen.useBuiltInKey),
    );
    await tester.tap(find.byKey(RuntimeSoulEditorScreen.useBuiltInKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Remove custom identity'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(store.text, 'Other writer');
    expect(find.text('Draft'), findsOneWidget);
    expect(
      find.text(
        'The agent identity was changed somewhere else. Open it again to see the latest version.',
      ),
      findsOneWidget,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_settings_soul_save.failed'),
          contains('errorCode=workspace_revision_conflict'),
          contains('errorRuntimeType='),
        ),
      ),
    );
  });

  testWidgets('leaving with unsaved edits asks before discarding', (
    tester,
  ) async {
    final store = FakeRuntimeSoulStore(text: 'Old');
    await pumpEditor(tester, store);
    await tester.enterText(
      find.byKey(RuntimeSoulEditorScreen.fieldKey),
      'Unsaved',
    );
    await tester.pump();

    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(RuntimeSoulEditorScreen), findsOneWidget);
    expect(find.text('Unsaved'), findsOneWidget);

    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Discard'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(RuntimeSoulEditorScreen), findsNothing);
    expect(store.text, 'Old');
    expect(store.calls, ['read']);
  });

  testWidgets('a failed load offers Retry', (tester) async {
    final store = FakeRuntimeSoulStore(text: 'Ada')..failRead = true;
    await pumpEditor(tester, store);

    expect(find.text("Couldn't load the agent identity."), findsOneWidget);
    store.failRead = false;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Ada'), findsOneWidget);
  });
}
