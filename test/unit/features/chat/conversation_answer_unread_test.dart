// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';

import '../../../helpers/test_database.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

void main() {
  final start = DateTime.utc(2026, 10, 18, 10);
  late AppDatabase db;
  late ProviderContainer container;
  late DriftHermesMessengerRepository hermes;
  late _Lifecycle lifecycle;

  setUp(() {
    db = createTestDatabase();
    lifecycle = _Lifecycle();
    when(() => lifecycle.isConversationOpen(any())).thenReturn(false);
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        appLifecycleServiceProvider.overrideWithValue(lifecycle),
      ],
    );
    hermes = DriftHermesMessengerRepository(db, now: () => start);
  });
  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<int> bind() async => (await hermes.bindChannel(
    gatewayId: 'gateway',
    localDeviceId: 'device',
    channelId: 'channel',
    displayName: 'Hermes',
  )).conversationId;

  Future<void> read(int id) async => hermes.markConversationRead(
    id,
    readThrough: (await (db.select(
      db.conversations,
    )..where((c) => c.id.equals(id))).getSingle()).updatedAt,
  );

  Future<void> deliver(
    int sequence,
    String text, {
    String? messageId,
    bool edit = false,
    HermesPrompt? prompt,
    HermesMessageDirection direction = HermesMessageDirection.inbound,
  }) => hermes.applyRemoteEventBatch(
    gatewayId: 'gateway',
    nextCursor: sequence,
    events: [
      HermesRemoteEvent(
        kind: edit ? HermesRemoteEventKind.edit : HermesRemoteEventKind.message,
        channelId: 'channel',
        eventId: 'event-$sequence',
        relayMessageId: messageId ?? 'message-$sequence',
        sequence: sequence,
        direction: direction,
        text: text,
        prompt: prompt,
        createdAt: start.add(Duration(seconds: sequence)),
      ),
    ],
  );

  Future<void> expectDot(
    WidgetTester tester,
    int id,
    bool expected, {
    String? reason,
  }) async {
    final conversation = await (db.select(
      db.conversations,
    )..where((c) => c.id.equals(id))).getSingle();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Consumer(
            builder: (context, ref, _) => Text(
              watchConversationHasUnread(ref, conversation) ? 'unread' : 'read',
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      if (!expected) {
        expect(find.text('unread'), findsNothing, reason: reason);
      }
    }
    expect(
      find.text(expected ? 'unread' : 'read'),
      findsOneWidget,
      reason: reason,
    );
  }

  testWidgets(
    'Hermes activity and growth edits stay read; answer counts once',
    (tester) async {
      final id = await bind();
      await read(id);
      final transient = HermesTransientStatusStore(now: () => start);
      try {
        transient.accept(
          HermesTransientStatusActive(
            gatewayId: 'gateway',
            channelId: 'channel',
            kind: HermesTransientStatusKind.typing,
            expiresAt: start.add(const Duration(seconds: 6)),
          ),
        );
        await expectDot(tester, id, false);
        await deliver(1, '🔎 web_search([\'query\'])\n{"query":"weather"}');
        await expectDot(
          tester,
          id,
          false,
          reason: 'tool progress is not an answer',
        );
        await deliver(
          2,
          '🔎 web_search([\'query\'])\n{"query":"weather"}\n'
          '💬 Checking the forecast.',
          messageId: 'message-1',
          edit: true,
        );
        await expectDot(
          tester,
          id,
          false,
          reason: 'reasoning growth is not an answer',
        );
        await deliver(3, '⏳ Working — checking the forecast');
        await expectDot(tester, id, false);
        await deliver(4, '💬 Checking another source.');
        await expectDot(tester, id, false);
        await deliver(5, 'The forecast is sunny.');
        await expectDot(tester, id, true);
        await deliver(
          6,
          'The forecast is sunny tomorrow.',
          messageId: 'message-5',
          edit: true,
        );
        await expectDot(tester, id, true);
        await read(id);
        await expectDot(tester, id, false);
        await deliver(
          7,
          'The forecast is sunny tomorrow morning.',
          messageId: 'message-5',
          edit: true,
        );
        await expectDot(
          tester,
          id,
          false,
          reason: 'editing an already read answer must not re-mark it',
        );
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        await transient.dispose();
      }
    },
  );

  testWidgets('Hermes needs-input notifies, status acknowledgements do not', (
    tester,
  ) async {
    final id = await bind();
    await read(id);
    await deliver(1, '✅ Approved once');
    await expectDot(
      tester,
      id,
      false,
      reason: 'approval status is not a fresh request',
    );
    await deliver(
      2,
      'Allow the command?',
      prompt: HermesPrompt(
        body: 'Allow the command?',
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
    await expectDot(tester, id, true);
    await read(id);
    await expectDot(tester, id, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final kind in ConversationKind.values) {
    testWidgets('open ${kind.name} chat has no dot before read write lands', (
      tester,
    ) async {
      final id = kind == ConversationKind.hermesRelay
          ? await bind()
          : await db
                .into(db.conversations)
                .insert(
                  ConversationsCompanion.insert(
                    title: 'Native',
                    lastReadAt: Value(start),
                  ),
                );
      if (kind == ConversationKind.hermesRelay) {
        await read(id);
        await deliver(1, 'Done');
      } else {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                content: 'Done',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                createdAt: Value(start.add(const Duration(seconds: 1))),
              ),
            );
      }
      await expectDot(tester, id, true);
      when(() => lifecycle.isConversationOpen(id)).thenReturn(true);
      await expectDot(
        tester,
        id,
        false,
        reason: 'no one-frame dot while the read write is pending',
      );
      when(() => lifecycle.isConversationOpen(id)).thenReturn(false);
      await expectDot(
        tester,
        id,
        true,
        reason: 'hiding the dot must not write a read mark',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('resuming an open chat clears a dot before the read write', (
    tester,
  ) async {
    final id = await bind();
    await read(id);
    await deliver(1, 'Done');
    await expectDot(tester, id, true);
    when(() => lifecycle.isConversationOpen(id)).thenReturn(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    // Keep the same widget mounted: only the lifecycle change can rebuild it.
    await tester.pump();
    expect(find.text('unread'), findsNothing);
    expect(find.text('read'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'native reasoning and tool rows stay read until answer completes',
    () async {
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Native',
              lastReadAt: Value(start),
            ),
          );
      Future<Set<int>> unread() => container
          .read(conversationUnreadReaderProvider)
          .watchUnseenLocalConversationIds()
          .first;
      Future<int> insert(
        String content, {
        String? thinking,
        String? calls,
        MessageRole role = MessageRole.assistant,
        MessageStatus status = MessageStatus.sent,
        required int second,
      }) => db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: id,
              content: content,
              role: role,
              status: status,
              thinkingContent: Value(thinking),
              toolCalls: Value(calls),
              createdAt: Value(start.add(Duration(seconds: second))),
            ),
          );
      await insert('', thinking: 'Think first', second: 1);
      expect(
        await unread(),
        isEmpty,
        reason: 'reasoning alone is not an answer',
      );
      await insert('I will search.', calls: '[{"id":"call"}]', second: 2);
      await insert('Tool data', role: MessageRole.tool, second: 3);
      expect(await unread(), isEmpty, reason: 'tool-call prose is interim');
      final answer = await insert(
        'The answer',
        status: MessageStatus.streaming,
        second: 4,
      );
      expect(await unread(), isEmpty);
      await (db.update(db.messages)..where((m) => m.id.equals(answer))).write(
        const MessagesCompanion(status: Value(MessageStatus.sent)),
      );
      expect(await unread(), {id});
    },
  );

  for (final interim in [
    (text: 'I will search.', calls: '[{"id":"call"}]'),
    (text: ' \t\n', calls: null),
  ]) {
    test(
      'native interim row stays read: ${interim.calls ?? "whitespace"}',
      () async {
        final id = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Native',
                lastReadAt: Value(start),
              ),
            );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                content: interim.text,
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                toolCalls: Value(interim.calls),
                createdAt: Value(start.add(const Duration(seconds: 1))),
              ),
            );
        expect(
          await container
              .read(conversationUnreadReaderProvider)
              .watchUnseenLocalConversationIds()
              .first,
          isEmpty,
        );
      },
    );
  }

  for (final status in [
    MessageStatus.failed,
    MessageStatus.cancelled,
    MessageStatus.interrupted,
  ]) {
    test('native $status notice is not a completed answer', () async {
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Native',
              lastReadAt: Value(start),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: id,
              content: 'Run stopped',
              role: MessageRole.assistant,
              status: status,
              createdAt: Value(start.add(const Duration(seconds: 1))),
            ),
          );
      expect(
        await container
            .read(conversationUnreadReaderProvider)
            .watchUnseenLocalConversationIds()
            .first,
        isEmpty,
      );
    });
  }

  testWidgets('an outbound Hermes message stays read', (tester) async {
    final id = await bind();
    await read(id);
    await deliver(
      1,
      'My message from another device',
      direction: HermesMessageDirection.outbound,
    );
    await expectDot(tester, id, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'known limitation: Hermes final edit after a seen draft stays read',
    (tester) async {
      final id = await bind();
      await read(id);
      await deliver(1, '```buttons\n[');
      await expectDot(tester, id, false);
      // Opening the channel reads through its activity time, including drafts.
      await read(id);
      await deliver(
        2,
        '```buttons\n[{"text":"Continue","send":"Continue"}]\n```',
        messageId: 'message-1',
        edit: true,
      );
      // Known limitation: needs a first-answer marker. The final edit keeps
      // the draft's creation time, which the earlier read mark already covers.
      // Keep this assertion until that marker and its migration are added.
      await expectDot(tester, id, false);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a limited legacy copy of Hermes progress stays read', (
    tester,
  ) async {
    final id = await bind();
    await read(id);
    await deliver(
      1,
      '$hermesLimitedCopyMarker'
      '🔎 web_search([\'query\'])\n{"query":"forecast"}',
    );
    await expectDot(tester, id, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hermes button drafts stay read until the actions arrive', (
    tester,
  ) async {
    final id = await bind();
    await read(id);
    await deliver(1, '```buttons\n[');
    await expectDot(tester, id, false, reason: 'unfinished blocks are drafts');
    await deliver(
      2,
      '```buttons\n[{"text":"Continue","send":"Continue"}]\n```',
      messageId: 'message-1',
      edit: true,
    );
    await expectDot(
      tester,
      id,
      true,
      reason: 'a finished block with visible actions needs attention',
    );
    await read(id);
    await deliver(
      3,
      '```buttons\n[{"text":"Continue","send":"Continue"}]\n```',
      messageId: 'message-1',
      edit: true,
    );
    await expectDot(tester, id, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hermes visible blocks count as an answer', (tester) async {
    final id = await bind();
    await read(id);
    await deliver(1, '```ui\n{"type":"chart","title":"Result"}\n```');
    await expectDot(tester, id, true);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('native media-only answer remains unread', () async {
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Native',
            lastReadAt: Value(start),
          ),
        );
    final messageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: id,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            createdAt: Value(start.add(const Duration(seconds: 1))),
          ),
        );
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: messageId,
            filePath: 'synthetic.png',
            fileName: 'synthetic.png',
            type: AttachmentType.image,
            fileSize: 1,
          ),
        );
    expect(
      await container
          .read(conversationUnreadReaderProvider)
          .watchUnseenLocalConversationIds()
          .first,
      {id},
    );
  });

  testWidgets('Hermes media-only content is unread', (tester) async {
    final id = await bind();
    await read(id);
    await deliver(1, ' ');
    final binding = await db.select(db.hermesMessageBindings).getSingle();
    await (db.update(db.messages)
          ..where((m) => m.id.equals(binding.localMessageId)))
        .write(const MessagesCompanion(content: Value('')));
    const mediaId = '11111111-1111-4111-8111-111111111111';
    // A saved, unavailable receipt still has a visible media card. No media
    // bytes or native vault operations are needed to project its unread state.
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: mediaId,
            generation: 1,
            direction: HermesMessageDirection.inbound,
            kind: HermesMediaKind.image,
            mimeType: 'image/png',
            displayName: 'Test.png',
            localName: '$mediaId.uhm',
            state: HermesMediaAssetState.unavailable,
            createdAt: start,
            updatedAt: start,
          ),
        );
    await db
        .into(db.hermesMessageMedia)
        .insert(
          HermesMessageMediaCompanion.insert(
            messageBindingId: Value(binding.id),
            assetId: mediaId,
            assetGeneration: 1,
            channelBindingId: binding.channelBindingId,
            role: HermesMediaLinkRole.receipt,
            direction: HermesMessageDirection.inbound,
            relayMediaId: const Value(mediaId),
            receiptMessageId: const Value('message-1'),
            eventId: const Value('event-1'),
            eventSequence: const Value(1),
            relayAccountGeneration: const Value(mediaId),
            relayGatewayGeneration: const Value(mediaId),
            appDeviceId: const Value(mediaId),
            appDeviceGeneration: const Value(mediaId),
            capabilityRevisionAtEvent: const Value(1),
            responsibility: const Value(HermesMediaResponsibility.fallbackOnly),
            inboundAttemptCount: const Value(0),
            transferState: HermesMediaTransferState.ready,
            cancelState: HermesMediaCancelState.none,
            createdAt: start,
            updatedAt: start,
          ),
        );
    await expectDot(tester, id, true);
    await read(id);
    await expectDot(tester, id, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an empty new Hermes channel is read', (tester) async {
    final id = await bind();
    final conversation = await (db.select(
      db.conversations,
    )..where((c) => c.id.equals(id))).getSingle();
    // The row alone is never proof that an answer exists.
    expect(conversation.lastReadAt, isNull);
    await expectDot(tester, id, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('native final answer keeps its old tool history', () async {
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Native',
            lastReadAt: Value(start),
          ),
        );
    Future<Set<int>> unread() => container
        .read(conversationUnreadReaderProvider)
        .watchUnseenLocalConversationIds()
        .first;
    Future<int> row(
      int second,
      String text, {
      String? calls,
      MessageRole role = MessageRole.assistant,
      String? toolId,
    }) => db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: id,
            content: text,
            role: role,
            status: MessageStatus.sent,
            toolCalls: Value(calls),
            toolCallId: Value(toolId),
            createdAt: Value(start.add(Duration(seconds: second))),
          ),
        );
    await row(1, 'I will search.', calls: '[{"id":"old"}]');
    await row(2, 'Tool data', role: MessageRole.tool, toolId: 'old');
    expect(await unread(), isEmpty);
    // A fresh call after the old result is still work, even with prose.
    final next = await row(3, 'I will search again.', calls: '[{"id":"new"}]');
    expect(await unread(), isEmpty);
    await row(4, 'More data', role: MessageRole.tool, toolId: 'new');
    final answer = await row(
      5,
      'Here is the answer.',
      calls: '[{"id":"old"},{"id":"new"}]',
    );
    expect(await unread(), {id});
    // Reading through the final answer must cover it, despite the audit copy.
    await (db.update(db.conversations)..where((c) => c.id.equals(id))).write(
      ConversationsCompanion(
        lastReadAt: Value(start.add(const Duration(seconds: 5))),
      ),
    );
    expect(await unread(), isEmpty);
    expect(next, lessThan(answer));
  });
}
