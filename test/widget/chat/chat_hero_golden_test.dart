// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart'
    show messageAttachmentsProvider;
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  final now = DateTime(2026, 7, 13, 14);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} night greeting golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            ...streamOverrides(settled: true),
            selectedModelKeyProvider.overrideWithBuild(
              (ref, notifier) => testModelGpt4o.uniqueKey,
            ),
            userDisplayNameProvider.overrideWithValue(const AsyncData('Marko')),
            chatNowProvider.overrideWithValue(DateTime(2026, 7, 13, 0, 30)),
          ],
          home: _ChatGoldenHost(
            desktop: formFactor.isDesktop,
            child: ChatScreen(desktopEmbedded: formFactor.isDesktop),
          ),
        );
        await expectLater(
          find.byType(ChatScreen),
          matchesGoldenFile(
            'goldens/chat_hero_night_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(db.close);
      });

      testWidgets(
        '${brightness.name} ${formFactor.name} empty chat hero golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ...overrides,
              ...streamOverrides(settled: true),
              ...workspaceOverrides(FakeWorkspaceFileStore()),
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => testModelGpt4o.uniqueKey,
              ),
              userDisplayNameProvider.overrideWithValue(
                const AsyncData('Marko'),
              ),
              chatNowProvider.overrideWithValue(now),
            ],
            home: _ChatGoldenHost(
              desktop: formFactor.isDesktop,
              child: ChatScreen(desktopEmbedded: formFactor.isDesktop),
            ),
          );

          await expectLater(
            find.byType(ChatScreen),
            matchesGoldenFile(
              'goldens/chat_hero_empty_${brightness.name}_${formFactor.name}.png',
            ),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(db.close);
        },
      );

      testWidgets(
        '${brightness.name} ${formFactor.name} populated chat hero golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);

          final conversation = buildTestConversation(
            id: 42,
            title: 'Product direction',
            modelId: testModelGpt4o.id,
            providerId: testModelGpt4o.provider.name,
          );
          final messages = <Message>[
            buildTestMessage(
              id: 101,
              conversationId: conversation.id,
              role: MessageRole.user,
              content:
                  'Turn these notes into a crisp launch brief for the team.',
              createdAt: DateTime(2026, 7, 13, 10, 30),
            ),
            buildTestMessage(
              id: 102,
              conversationId: conversation.id,
              role: MessageRole.assistant,
              modelId: 'openai/gpt-4o',
              content:
                  'Lead with the customer outcome, then make the rollout easy to scan. Keep the first release focused and link the evidence at https://unboundchat.app.',
              createdAt: DateTime(2026, 7, 13, 10, 31),
            ),
          ];
          const attachment = Attachment(
            id: 7,
            messageId: 101,
            filePath: '/tmp/launch-brief.pdf',
            fileName: 'launch-brief.pdf',
            type: AttachmentType.document,
            fileSize: 184320,
            mimeType: 'application/pdf',
          );

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ...overrides,
              ...streamOverrides(settled: true),
              ...workspaceOverrides(FakeWorkspaceFileStore()),
              messageAttachmentsProvider(
                101,
              ).overrideWithValue(const AsyncData([attachment])),
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => testModelGpt4o.uniqueKey,
              ),
              paginatedMessagesProvider(
                conversation.id,
              ).overrideWith(() => _GoldenPages(conversation.id, messages)),
              conversationProvider(
                conversation.id,
              ).overrideWithValue(AsyncData(conversation)),
              liveConversationProvider(
                conversation.id,
              ).overrideWithValue(AsyncData(conversation)),
              conversationSystemPromptProvider(
                conversation.id,
              ).overrideWithValue(const AsyncData(null)),
              chatClockProvider.overrideWithValue(() => now),
            ],
            home: _ChatGoldenHost(
              desktop: formFactor.isDesktop,
              child: ChatScreen(
                conversationId: conversation.id,
                desktopEmbedded: formFactor.isDesktop,
              ),
            ),
          );

          final container = ProviderScope.containerOf(
            tester.element(find.byType(ChatScreen)),
          );
          expect(container.read(messageAttachmentsProvider(101)).value, const [
            attachment,
          ]);
          expect(find.text('launch-brief.pdf'), findsOneWidget);
          expect(find.text('Gpt 4o'), findsOneWidget);

          await expectLater(
            find.byType(ChatScreen),
            matchesGoldenFile(
              'goldens/chat_hero_populated_${brightness.name}_${formFactor.name}.png',
            ),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(db.close);
        },
      );
    }
  }
}

class _GoldenPages extends PaginatedMessagesNotifier {
  _GoldenPages(super.conversationId, this.fixture);

  final List<Message> fixture;

  @override
  PaginatedMessagesState build() =>
      PaginatedMessagesState(messages: fixture, hasMoreMessages: false);
}

class _ChatGoldenHost extends StatelessWidget {
  const _ChatGoldenHost({required this.desktop, required this.child});

  final bool desktop;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      AppCanvas(child: desktop ? Scaffold(body: child) : child);
}
