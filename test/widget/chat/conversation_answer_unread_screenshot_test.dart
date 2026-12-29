// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/real_icon_model.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

const _output = 'build/reports/p168-unread/screenshots';

void main() {
  final capture = Platform.environment['UNBOUND_CAPTURE_UNREAD'] == '1';
  if (capture) setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      testWidgets('answer dots ${brightness.name} ${form.name}', (
        tester,
      ) async {
        await warmRealIconModel();
        final setup = createTestOverrides();
        final db = setup.db;
        final now = DateTime.utc(2026, 10, 18, 10);
        final repository = DriftHermesMessengerRepository(db, now: () => now);
        final expected = <int, bool>{};
        final lifecycle = _Lifecycle();
        when(() => lifecycle.isConversationOpen(any())).thenReturn(false);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(db.close);
        });

        Future<int> channel(
          String name,
          String text, {
          HermesPrompt? prompt,
          bool readAnswer = false,
          bool open = false,
        }) async {
          final binding = await repository.bindChannel(
            gatewayId: 'gateway',
            localDeviceId: 'device',
            channelId: name,
            displayName: name,
          );
          await repository.applyRemoteEventBatch(
            gatewayId: 'gateway',
            nextCursor: expected.length + 1,
            events: [
              HermesRemoteEvent(
                kind: HermesRemoteEventKind.message,
                channelId: name,
                eventId: 'event-${expected.length}',
                relayMessageId: name,
                sequence: expected.length + 1,
                direction: HermesMessageDirection.inbound,
                text: text,
                createdAt: now.add(const Duration(seconds: 1)),
                prompt: prompt,
              ),
            ],
          );
          if (readAnswer) {
            await repository.markConversationRead(
              binding.conversationId,
              readThrough: now.add(const Duration(seconds: 1)),
            );
          }
          if (open) {
            when(
              () => lifecycle.isConversationOpen(binding.conversationId),
            ).thenReturn(true);
          }
          expected[binding.conversationId] =
              prompt != null ||
              (!readAnswer && !open && name == 'Hermes answer');
          return binding.conversationId;
        }

        await channel(
          'Hermes working',
          '🔎 web_search([\'query\'])\n'
              '{"query":"forecast"}\n💬 Checking the forecast.',
        );
        await channel('Hermes answer', 'The forecast is sunny.');
        await channel(
          'Hermes answer already read',
          'The forecast is sunny.',
          readAnswer: true,
        );
        await channel(
          'Hermes needs input',
          'Allow this command?',
          prompt: HermesPrompt(
            body: 'Allow this command?',
            promptId: 'abcdef.12345678',
            kind: HermesPromptKind.approval,
            options: const [
              HermesPromptOption(
                id: 'once',
                label: 'Allow Once',
                style: HermesPromptOptionStyle.primary,
              ),
              HermesPromptOption(
                id: 'deny',
                label: 'Deny',
                style: HermesPromptOptionStyle.danger,
              ),
            ],
            state: HermesPromptState.open,
            ownerEvidence: HermesPromptOwnerEvidence.matching,
            selectedOptionId: null,
          ),
        );
        await channel('Hermes open chat', 'Done', open: true);
        for (final answering in [false, true]) {
          final id = await db
              .into(db.conversations)
              .insert(
                ConversationsCompanion.insert(
                  title: answering ? 'Native answer' : 'Native thinking',
                  lastReadAt: Value(now),
                ),
              );
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: id,
                  content: answering ? 'The answer.' : '',
                  thinkingContent: Value(
                    answering ? null : 'Checking the data',
                  ),
                  role: MessageRole.assistant,
                  status: MessageStatus.sent,
                  createdAt: Value(now.add(const Duration(seconds: 1))),
                ),
              );
          expected[id] = answering;
        }
        final conversations = await db.select(db.conversations).get();
        prepareDesignGoldenViewport(tester, form);
        const key = ValueKey('answer-dots');
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: form,
          // Riverpod pauses live projections under a disabled TickerMode.
          // Keep them active; the harness still enables reduced motion.
          tickerModeEnabled: true,
          overrides: [
            ...setup.overrides,
            ...streamOverrides(),
            appLifecycleServiceProvider.overrideWithValue(lifecycle),
          ],
          home: RepaintBoundary(
            key: key,
            child: AppCanvas(
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 412,
                    child: ListView(
                      children: [
                        for (final conversation in conversations)
                          ConversationRow(
                            key: ValueKey(conversation.id),
                            conversation: conversation,
                            onTap: () {},
                            onContextMenu: (_) {},
                            onDelete: () async => false,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        for (final entry in expected.entries) {
          final title = conversations
              .firstWhere((c) => c.id == entry.key)
              .title;
          // Phone swipe actions merge semantics above the keyed row. Match
          // the unique title in the resulting tree instead of its widget path.
          final dot = find.bySemanticsLabel(
            RegExp(RegExp.escape('$title, Unread messages')),
          );
          expect(dot, entry.value ? findsOneWidget : findsNothing);
          final label = tester.widget<Text>(find.text(title));
          expect(
            label.style?.fontWeight,
            entry.value ? FontWeight.w700 : FontWeight.w600,
          );
        }
        expect(tester.takeException(), isNull);
        if (capture) {
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(key),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 1);
            try {
              final bytes = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              Directory(_output).createSync(recursive: true);
              File(
                '$_output/${brightness.name}-${form.name}.png',
              ).writeAsBytesSync(bytes!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(db.close);
      });
    }
  }
}
