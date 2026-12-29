// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/debug_control/account_lifecycle_handler.dart';
import 'package:unboundchat/services/debug_control/debug_control_server.dart';
import 'package:unboundchat/services/debug_control/input_dispatcher.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';
import 'package:unboundchat/services/debug_control/state_inspector.dart';
import 'package:unboundchat/services/debug_control/step_recorder.dart';
import 'package:unboundchat/services/debug_control/widget_inspector.dart'
    as agent_inspector;
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ProviderContainer container;
  late DebugControlServer server;
  late List<String> logLines;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = createTestDatabase();
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    server = _buildServer(container);
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    container.dispose();
    await db.close();
  });

  test('invalid RPC envelope types receive correlated errors', () async {
    for (final envelope in <Map<String, dynamic>>[
      {'method': 42},
      {'method': 'app.observe', 'params': []},
      {'method': 'app.observe', 'params': 'invalid'},
      {},
    ]) {
      final response = await server.handleRequestForTesting({
        'id': 9,
        ...envelope,
      });
      expect(response['id'], 9);
      expect(response['error'], isA<Map>());
      expect(response['result'], isNull);
    }
  });

  test(
    'app.clearState completes the typed transaction before reporting success',
    () async {
      final seeded = await _seedClearStateGraph(db);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('clear-state-sentinel', 'retained-until-success');

      final sawSeededRows = Completer<void>();
      final sawEmptyRows = Completer<void>();
      final emissions = <List<Conversation>>[];
      final watcher = db.select(db.conversations).watch().listen((rows) {
        emissions.add(rows);
        if (rows.length == 1 && !sawSeededRows.isCompleted) {
          sawSeededRows.complete();
        }
        if (rows.isEmpty && !sawEmptyRows.isCompleted) {
          sawEmptyRows.complete();
        }
      });
      addTearDown(watcher.cancel);
      await sawSeededRows.future.timeout(const Duration(seconds: 2));

      final response = await server.handleRequestForTesting({
        'id': 1,
        'method': 'app.clearState',
        'params': <String, dynamic>{},
      });

      expect(response, {
        'id': 1,
        'result': {'ok': true},
      });
      await sawEmptyRows.future.timeout(const Duration(seconds: 2));
      expect(emissions.last, isEmpty);
      expect(await db.select(db.folders).get(), isEmpty);
      expect(await db.select(db.systemPrompts).get(), isEmpty);
      expect(await db.select(db.conversations).get(), isEmpty);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.attachments).get(), isEmpty);
      expect(await db.select(db.citations).get(), isEmpty);
      expect(await db.select(db.searchImages).get(), isEmpty);
      expect(await db.select(db.toolData).get(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(await db.select(db.syncState).get(), isEmpty);
      expect(await db.select(db.costEvents).get(), isEmpty);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);

      final retainedRun = await (db.select(
        db.agentRuns,
      )..where((table) => table.id.equals(seeded.agentRunId))).getSingle();
      expect(retainedRun.conversationId, isNull);
      expect(retainedRun.assistantMessageId, isNull);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
      expect(prefs.getString('clear-state-sentinel'), isNull);
      expect(
        logLines.where((line) => line.contains('typed delete failed')),
        isEmpty,
      );
    },
  );

  test('app.clearState returns a sanitized non-ok response and rolls back a '
      'mid-clear database failure', () async {
    final seeded = await _seedClearStateGraph(db);
    final systemPromptCountBefore =
        (await db.select(db.systemPrompts).get()).length;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('clear-state-sentinel', 'must-survive-failure');
    await db.customStatement('''
        CREATE TRIGGER fail_clear_messages
        BEFORE DELETE ON messages
        BEGIN
          SELECT RAISE(ABORT, 'sensitive-trigger-detail');
        END
      ''');

    final response = await server.handleRequestForTesting({
      'id': 2,
      'method': 'app.clearState',
      'params': <String, dynamic>{},
    });

    expect(response['result'], isNull);
    expect(response['error'], {
      'code': 'method_failed',
      'message': contains(
        'clearState database clear failed (errorType=SqliteException)',
      ),
    });
    expect(
      (response['error'] as Map<String, dynamic>)['message'],
      isNot(contains('sensitive-trigger-detail')),
    );

    expect(await db.select(db.folders).get(), hasLength(1));
    expect(
      await db.select(db.systemPrompts).get(),
      hasLength(systemPromptCountBefore),
    );
    expect(await db.select(db.conversations).get(), hasLength(1));
    expect(await db.select(db.messages).get(), hasLength(1));
    expect(await db.select(db.attachments).get(), hasLength(1));
    expect(await db.select(db.citations).get(), hasLength(1));
    expect(await db.select(db.searchImages).get(), hasLength(1));
    expect(await db.select(db.toolData).get(), hasLength(1));
    expect(await db.select(db.syncQueue).get(), hasLength(1));
    expect(await db.select(db.syncState).get(), hasLength(1));
    expect(await db.select(db.costEvents).get(), hasLength(1));
    expect(await db.select(db.subscriptionCache).get(), hasLength(1));

    final retainedRun = await (db.select(
      db.agentRuns,
    )..where((table) => table.id.equals(seeded.agentRunId))).getSingle();
    expect(retainedRun.conversationId, seeded.conversationId);
    expect(retainedRun.assistantMessageId, seeded.messageId);
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect(prefs.getString('clear-state-sentinel'), 'must-survive-failure');
  });
}

DebugControlServer _buildServer(ProviderContainer container) {
  final ringBuffer = LogRingBuffer();
  final sessionLogger = SessionLogger(ringBuffer: ringBuffer);
  final widgetInspector = agent_inspector.WidgetInspector(
    repaintBoundaryKey: GlobalKey(),
    sessionLogger: sessionLogger,
  );
  return DebugControlServer(
    container: container,
    widgetInspector: widgetInspector,
    stateInspector: StateInspector(container),
    inputDispatcher: InputDispatcher(navigatorKey: GlobalKey()),
    accountLifecycleHandler: AccountLifecycleHandler(container: container),
    stepRecorder: StepRecorder(
      widgetInspector: widgetInspector,
      sessionLogger: sessionLogger,
      ringBuffer: ringBuffer,
    ),
    sessionLogger: sessionLogger,
    ringBuffer: ringBuffer,
  );
}

Future<({int conversationId, int messageId, int agentRunId})>
_seedClearStateGraph(AppDatabase db) async {
  final folder = await db
      .into(db.folders)
      .insertReturning(FoldersCompanion.insert(name: 'Clear-state folder'));
  final prompt = await db
      .into(db.systemPrompts)
      .insertReturning(
        SystemPromptsCompanion.insert(
          name: 'Clear-state prompt',
          content: 'System prompt content',
        ),
      );
  final conversation = await db
      .into(db.conversations)
      .insertReturning(
        ConversationsCompanion.insert(
          title: 'Clear-state conversation',
          folderId: Value(folder.id),
          systemPromptId: Value(prompt.id),
        ),
      );
  final message = await db
      .into(db.messages)
      .insertReturning(
        MessagesCompanion.insert(
          conversationId: conversation.id,
          content: 'Clear-state message',
          role: MessageRole.assistant,
          status: MessageStatus.sent,
        ),
      );
  await db
      .into(db.attachments)
      .insert(
        AttachmentsCompanion.insert(
          messageId: message.id,
          filePath: '/tmp/clear-state-attachment',
          fileName: 'attachment.txt',
          type: AttachmentType.document,
          fileSize: 1,
        ),
      );
  await db
      .into(db.citations)
      .insert(
        CitationsCompanion.insert(
          messageId: message.id,
          url: 'https://example.com/citation',
        ),
      );
  await db
      .into(db.searchImages)
      .insert(
        SearchImagesCompanion.insert(
          messageId: message.id,
          url: 'https://example.com/image.png',
        ),
      );
  await db
      .into(db.toolData)
      .insert(
        ToolDataCompanion.insert(
          conversationId: conversation.id,
          category: 'clear-state',
          data: '{}',
        ),
      );
  final agentRun = await db
      .into(db.agentRuns)
      .insertReturning(
        AgentRunsCompanion.insert(
          conversationId: Value(conversation.id),
          assistantMessageId: Value(message.id),
          title: 'Retained agent run',
          query: 'Clear all local state',
          status: AgentRunStatus.completed,
        ),
      );
  await db
      .into(db.syncQueue)
      .insert(
        SyncQueueCompanion.insert(
          entityType: 'message',
          entityId: message.id,
          operation: SyncOperation.create,
        ),
      );
  await db
      .into(db.syncState)
      .insert(SyncStateCompanion.insert(entityType: 'message'));
  await db
      .into(db.costEvents)
      .insert(
        CostEventsCompanion.insert(
          apiKeyHash: 'sanitized-key-hash',
          modelId: 'test/model',
          cost: 0.01,
        ),
      );
  await db
      .into(db.subscriptionCache)
      .insert(
        SubscriptionCacheCompanion.insert(
          userId: 'clear-state-user',
          status: SubscriptionPlanStatus.active,
        ),
      );

  return (
    conversationId: conversation.id,
    messageId: message.id,
    agentRunId: agentRun.id,
  );
}
