// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/system_prompt_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _Repository extends Mock implements ConversationRepository {}

void main() {
  setUp(initTestPreferences);

  for (final clear in [false, true]) {
    testWidgets(
      'persona write failure clear=$clear preserves selection and retries',
      (tester) async {
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        final repository = _Repository();
        final write = Completer<void>();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final prompt = SystemPrompt(
          id: 2,
          name: 'Test persona',
          content: 'private-content-canary',
          defaultModelKey: 'persona-model',
          localRevision: 0,
          pendingSync: false,
          isDeleted: false,
          isBuiltIn: false,
          isDefault: false,
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        );
        when(
          () => repository.updateSystemPrompt(1, clear ? null : 2),
        ).thenAnswer((_) => write.future);
        var changes = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...fixture.overrides,
              conversationRepositoryProvider.overrideWithValue(repository),
              conversationSystemPromptProvider(
                1,
              ).overrideWith((ref) async => prompt),
              conversationProvider(1).overrideWith((ref) async => null),
              systemPromptsProvider.overrideWith(
                (ref) => Stream.value([prompt]),
              ),
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => 'original-model',
              ),
            ],
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showSystemPromptSheet(
                    context: context,
                    conversationId: 1,
                    onChanged: () => changes++,
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        final container = ProviderScope.containerOf(
          tester.element(find.text('Open')),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        final l10n = AppLocalizationsEn();
        await tester.tap(find.text(clear ? l10n.none : prompt.name));
        await tester.pump();
        expect(container.read(selectedModelKeyProvider), 'original-model');
        write.completeError(StateError('private-error-canary'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(container.read(selectedModelKeyProvider), 'original-model');
        expect(changes, 0);
        expect(find.text(l10n.managePrompts), findsOneWidget);
        expect(find.text(l10n.failedToSave(l10n.unknownError)), findsOneWidget);
        expect(
          logs.join('\n'),
          contains('event=settings.system_prompt_write.failed'),
        );
        expect(logs.join('\n'), contains('errorType=StateError'));
        expect(logs.join('\n'), contains('errorCode='));
        expect(logs.join('\n'), isNot(contains('private-content-canary')));
        expect(logs.join('\n'), isNot(contains('private-error-canary')));

        when(
          () => repository.updateSystemPrompt(1, clear ? null : 2),
        ).thenAnswer((_) async {});
        await tester.tap(find.text(clear ? l10n.none : prompt.name));
        await tester.pumpAndSettle();
        expect(changes, 1);
        expect(
          container.read(selectedModelKeyProvider),
          clear ? 'original-model' : 'persona-model',
        );
        expect(find.text(l10n.managePrompts), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
