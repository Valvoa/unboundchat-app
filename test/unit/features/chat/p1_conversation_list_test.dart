// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

ConversationListItem row(int id, int time, {bool archived = false}) =>
    ConversationListItem(
      localConversationId: id,
      kind: id.isEven ? ConversationKind.local : ConversationKind.hermesRelay,
      title: 'Chat $id',
      engineLabel: 'Engine $id',
      activityAt: DateTime.fromMillisecondsSinceEpoch(time),
      createdAt: DateTime.fromMillisecondsSinceEpoch(time),
      preview: 'Saved text',
      unread: true,
      archived: archived,
      availability: ConversationListAvailability.available,
      origin: null,
      pendingMutation: null,
    );

class Engines implements ChatEnginePort {
  final drafts = <EngineRef>[];
  @override
  Future<EngineDraftResult> createDraft(EngineRef engine) async {
    drafts.add(engine);
    return EngineDraftResult.created(100 + drafts.length);
  }

  @override
  Stream<ChatEngineCatalog> watchCatalog() => const Stream.empty();
  @override
  Future<EngineRef?> engineForConversation(int id) async => null;
}

class FailingList implements ConversationListPort {
  @override
  Stream<List<ConversationListItem>> watchItems() => Stream.error(
    const FormatException('private stored content must not enter logs'),
  );

  @override
  Future<ConversationMutationOutcome> setArchived(int id, bool archived) =>
      throw UnimplementedError();
  @override
  Future<ConversationMutationOutcome> rename(int id, String title) =>
      throw UnimplementedError();
  @override
  Future<ConversationMutationOutcome> delete(int id) =>
      throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'list errors stay visible and log only a stable code and type',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          conversationListPortProvider.overrideWithValue(FailingList()),
        ],
      );
      addTearDown(container.dispose);
      final settled = Completer<AsyncValue<List<ConversationListItem>>>();
      final subscription = container.listen(conversationListViewProvider, (
        _,
        next,
      ) {
        if (next.hasError && !settled.isCompleted) settled.complete(next);
      }, fireImmediately: true);
      addTearDown(subscription.close);
      expect((await settled.future).error, isA<FormatException>());
      expect(
        lines,
        contains(
          allOf(
            contains('event=chat.conversation_list_load.failed'),
            contains('errorCode=conversation_list_load_failed'),
            contains('errorType=FormatException'),
          ),
        ),
      );
      expect(lines.join('\n'), isNot(contains('private stored content')));
    },
  );

  test('mixed activity ordering, local-ID tie break and no duplicates', () {
    final rows = normalizeConversationList([
      row(1, 10),
      row(2, 20),
      row(3, 20),
      row(2, 20),
    ]);
    expect(rows.map((r) => r.localConversationId), [3, 2, 1]);
    expect(rows.map((r) => r.kind).toSet(), ConversationKind.values.toSet());
  });

  test('archive hides main row but keeps archived and search rows', () {
    final rows = [row(1, 10), row(2, 20, archived: true)];
    expect(visibleConversationItems(rows).map((r) => r.localConversationId), [
      1,
    ]);
    expect(
      visibleConversationItems(rows, archived: true).single.archived,
      true,
    );
    expect(rows.where((r) => r.title.contains('2')).single.archived, true);
  });

  test(
    'unknown delete keeps the send fence; stale results cannot clear a new fence',
    () {
      final container = ProviderContainer(
        overrides: [
          conversationListViewProvider.overrideWithValue(
            AsyncData([row(1, 10)]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final busy = container.read(conversationListBusyProvider.notifier);
      final first = busy.begin(1, ConversationListPendingMutation.delete)!;
      busy.settle(1, ConversationMutationOutcome.unknown, first);
      expect(container.read(conversationListSendBlockedProvider(1)), true);
      busy.settle(1, ConversationMutationOutcome.rejected, first);
      expect(container.read(conversationListSendBlockedProvider(1)), false);
      final second = busy.begin(1, ConversationListPendingMutation.delete)!;
      busy.settle(1, ConversationMutationOutcome.rejected, first);
      expect(container.read(conversationListSendBlockedProvider(1)), true);
      busy.settle(1, ConversationMutationOutcome.confirmed, second);
      expect(container.read(conversationListSendBlockedProvider(1)), false);
    },
  );

  test('Projects still exclude Hermes even with a saved project id', () {
    final now = DateTime(2026);
    final metadata = [
      for (var id = 1; id <= 2; id++)
        Conversation(
          id: id,
          title: 'Chat $id',
          createdAt: now,
          updatedAt: now,
          kind: id.isOdd
              ? ConversationKind.hermesRelay
              : ConversationKind.local,
          projectId: 8,
          isBookmarked: true,
          isAgentic: false,
          localRevision: 0,
          pendingSync: false,
          isDeleted: false,
        ),
    ];
    final filtered = const ProjectFilter(
      8,
    ).applyItems([row(1, 30), row(2, 20)], metadata);
    expect(filtered.single.localConversationId, 2);
    expect(
      const Favorites().applyItems([row(1, 30), row(2, 20)], metadata).length,
      2,
    );
  });

  test(
    'agent new chat and engine switch create drafts, keep old chat',
    () async {
      final port = Engines();
      const agent = HermesEngine(gatewayId: 'home');
      const other = HermesEngine(gatewayId: 'work');
      const model = ByokEngine(providerId: 'openAi', modelId: 'model');
      expect((await selectChatEngine(port, agent)).conversationId, 101);
      expect(
        (await selectChatEngine(
          port,
          other,
          conversationId: 7,
          currentEngine: agent,
        )).conversationId,
        102,
      );
      expect(
        (await selectChatEngine(
          port,
          model,
          conversationId: 7,
          currentEngine: agent,
        )).conversationId,
        103,
      );
      expect(
        (await selectChatEngine(
          port,
          agent,
          conversationId: 7,
          currentEngine: agent,
        )).conversationId,
        104,
      );
      expect(port.drafts, [agent, other, model, agent]);
      final native = await selectChatEngine(
        port,
        model,
        conversationId: 8,
        currentEngine: model,
      );
      expect(native.useNativeModelSelection, true);
      expect(port.drafts.length, 4);
    },
  );
}
