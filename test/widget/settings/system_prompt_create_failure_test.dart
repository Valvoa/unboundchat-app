// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/settings/presentation/screens/system_prompts_screen_body.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _MockSystemPromptRepository extends Mock
    implements SystemPromptRepository {}

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  for (final clear in [false, true]) {
    testWidgets('failed default write clear=$clear reports failure only', (
      tester,
    ) async {
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final repository = _MockSystemPromptRepository();
      final l10n = AppLocalizationsEn();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final prompt = SystemPrompt(
        id: 1,
        name: 'Test persona',
        content: 'private-canary',
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
        isBuiltIn: true,
        isDefault: true,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );
      when(
        repository.watchAllPrompts,
      ).thenAnswer((_) => Stream.value([prompt]));
      when(
        () => repository.setDefaultPrompt(1),
      ).thenAnswer((_) async => throw StateError('fixture'));
      when(
        repository.clearDefaultPrompt,
      ).thenAnswer((_) async => throw StateError('fixture'));
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            systemPromptRepositoryProvider.overrideWithValue(repository),
          ],
          child: const Scaffold(body: SystemPromptsBody()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(clear ? l10n.none : prompt.name).first);
      await tester.pumpAndSettle();
      expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
      expect(
        find.text(
          clear ? l10n.defaultCleared : l10n.promptSetAsDefault(prompt.name),
        ),
        findsNothing,
      );
      expect(
        logs.join('\n'),
        contains('event=settings.system_prompt_write.failed'),
      );
      expect(logs.join('\n'), contains('errorType=StateError'));
      expect(logs.join('\n'), isNot(contains('private-canary')));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('failed prompt creation logs and shows localized feedback', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides(effectivePro: false);
    addTearDown(db.close);
    final repository = _MockSystemPromptRepository();
    final emittedLines = <String>[];
    final l10n = AppLocalizationsEn();
    const promptName = 'Private test persona';
    const promptContent = 'Private authored instructions';

    AppLogger.instance.installSessionSink(emittedLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);

    when(repository.watchAllPrompts).thenAnswer((_) => Stream.value(const []));
    when(
      () => repository.createPrompt(
        name: any(named: 'name'),
        content: any(named: 'content'),
        icon: any(named: 'icon'),
        isDefault: any(named: 'isDefault'),
        defaultModelKey: any(named: 'defaultModelKey'),
      ),
    ).thenAnswer((_) async => throw StateError('prompt_write_failed'));

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          systemPromptRepositoryProvider.overrideWithValue(repository),
        ],
        child: const Scaffold(body: SystemPromptsBody(embedded: true)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    await tester.tap(find.byTooltip(l10n.createPrompt));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).at(0), promptName);
    await tester.enterText(find.byType(TextFormField).at(1), promptContent);
    await tester.tap(find.text(l10n.create).last);
    await tester.pumpAndSettle();

    expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
    final failureEvents = emittedLines
        .where(
          (line) => line.contains(LogEvents.settingsSystemPromptWriteFailed.id),
        )
        .toList();
    expect(failureEvents, hasLength(1));
    expect(failureEvents.single, contains('operation=create'));
    expect(failureEvents.single, contains('errorType=StateError'));
    expect(failureEvents.single, isNot(contains(promptName)));
    expect(failureEvents.single, isNot(contains(promptContent)));
    verify(
      () => repository.createPrompt(
        name: promptName,
        content: promptContent,
        icon: any(named: 'icon'),
        isDefault: false,
        defaultModelKey: null,
      ),
    ).called(1);
    expect(tester.takeException(), isNull);
  });
}
