// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

class _SingleViewEngine extends Fake implements BrowserSessionEngine {
  String? active;
  Completer<void>? closeGate;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    if (active != null && active != sessionId) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_session_busy',
      );
    }
    active = sessionId;
    return BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
        now: DateTime.utc(2026),
      ),
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {
    if (active == sessionId) {
      await closeGate?.future;
      active = null;
    }
  }
}

class _BrowsingGateway extends CountingGateway {
  _BrowsingGateway(this.browser);
  final AgentBrowserSessionService browser;
  RuntimeTurnScope? scope;
  Future<void>? completion;
  _ReleaseLease? lease;
  bool takeover = false;

  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {
    this.completion = completion;
    turn.token.backgroundLease = lease;
    scope = turn;
    final opened = await browser.openUrl(
      runId: turn.run.id,
      url: 'https://example.com',
    );
    expect(opened.isSuccess, isTrue);
    if (takeover) await browser.requestTakeover(opened.sessionId, 'login');
  }
}

class _ThrowingCleanupBrowser extends AgentBrowserSessionService {
  _ThrowingCleanupBrowser() : super(engine: _SingleViewEngine());

  @override
  Future<void> closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  }) async {
    throw StateError('controlled cleanup dependency failure');
  }
}

class _ReleaseLease extends Fake implements BackgroundStreamingLease {
  bool released = false;

  @override
  Future<void> release({
    bool showCompletionNotification = false,
    String? conversationTitle,
    bool wasSuccessful = true,
    int? conversationId,
    int? messageId,
  }) async {
    released = true;
  }
}

class _PausedGateway extends _BrowsingGateway {
  _PausedGateway(super.browser, this.runs);
  final AgentRunRepository runs;
  final waiting = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    final args = Map<String, dynamic>.from(request.arguments);
    final digest = AgentPauseRepository.digestArguments(args);
    await runs.pauses.save(
      AgentPauseRecord(
        runId: request.turn.run.id,
        accountNamespace: AgentPauseRepository.namespaceFor(
          request.turn.token.localDataIdentity!,
        ),
        capability: 'todo_list',
        arguments: args,
        argumentsDigest: digest,
        payloadDigest: digest,
        permissionCategory: 'workspace_read',
        permissionScope: null,
        deadline: DateTime.now().add(const Duration(minutes: 1)),
        stepId: 0,
        toolCallId: request.toolCallId,
        continuation: {
          'version': 2,
          'pendingTools': [
            {
              'id': request.toolCallId,
              'function': {'name': 'todo_list', 'arguments': jsonEncode(args)},
            },
          ],
        },
      ),
    );
    waiting.complete();
    await resume.future;
    await runs.pauses.delete(request.turn.run.id);
    return super.invoke(request);
  }
}

void main() {
  for (final exit in [
    'error',
    'Stop',
    'code timeout',
    'takeover',
    'hung close',
    'pause',
  ]) {
    test('browser turn exit: $exit', () async {
      final db = createTestDatabase();
      final engine = _SingleViewEngine();
      if (exit == 'hung close') engine.closeGate = Completer<void>();
      final browser = AgentBrowserSessionService(
        engine: engine,
        cleanupTimeout: const Duration(milliseconds: 20),
      );
      addTearDown(() async {
        if (engine.closeGate case final gate?) {
          if (!gate.isCompleted) gate.complete();
        }
        await browser.dispose();
        await db.close();
      });
      final conversations = ConversationRepositoryImpl(db);
      final runs = AgentRunRepository(db);
      final gateway = exit == 'pause'
          ? _PausedGateway(browser, runs)
          : _BrowsingGateway(browser);
      gateway.takeover = exit == 'takeover';
      final modelStarted = Completer<void>();
      final release = Completer<void>();
      Stream<StreamingChunk> heldReply() async* {
        modelStarted.complete();
        await release.future;
        yield const StreamingChunk(content: 'done');
      }

      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: ScriptedModel([
          if (exit == 'error')
            badRequestReply()
          else if (exit == 'Stop' || exit == 'code timeout')
            heldReply
          else if (exit == 'pause')
            toolCallReply('pause')
          else
            textReply('done'),
          if (exit == 'pause') textReply('done'),
        ]),
        gateway: gateway,
        browserSessions: browser,
      );
      final settled = Completer<void>();
      facade.onWorkSettled = () {
        if (!facade.hasActiveTurns && !settled.isCompleted) settled.complete();
      };
      final chat = await conversations.createConversation(
        title: 'A',
        modelId: harnessModel.id,
        providerId: harnessModel.provider.name,
      );
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: true,
          text: 'browse',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(sent.status, RuntimeSendStatus.started);
      if (exit == 'Stop' || exit == 'code timeout') {
        await modelStarted.future;
        if (exit == 'Stop') {
          final stopped = facade.stop(chat.id);
          release.complete();
          await stopped;
        } else {
          // Code timeout uses the same turn token. No code sandbox is replaced.
          gateway.scope!.token.cancel();
          release.complete();
        }
      }
      if (gateway is _PausedGateway) {
        await gateway.waiting.future;
        final pause = await runs.pauses.get(gateway.scope!.run.id);
        expect(pause, isNotNull);
        expect(pause!.isStructurallyValid, isTrue);
        expect(facade.isTurnActive(chat.id), isTrue);
        expect(browser.sessionsForRun(gateway.scope!.run.id), hasLength(1));
        expect(engine.active, isNotNull);
        gateway.resume.complete();
      }
      await settled.future.timeout(const Duration(seconds: 3));
      final next = await browser.openUrl(
        runId: 999,
        url: 'https://example.com',
      );
      if (exit == 'takeover' || exit == 'hung close') {
        expect(next.errorType, 'browser_session_busy');
        if (exit == 'takeover') {
          expect(browser.sessionsForRun(gateway.scope!.run.id), hasLength(1));
          await browser.endTakeover(engine.active!);
        } else {
          expect(browser.sessionsForRun(gateway.scope!.run.id), isEmpty);
          engine.closeGate!.complete();
        }
        expect(
          (await browser.openUrl(
            runId: 999,
            url: 'https://example.com',
          )).isSuccess,
          isTrue,
        );
      } else {
        expect(next.isSuccess, isTrue, reason: next.errorType);
      }
      facade.dispose();
    });
  }

  test(
    'throwing browser cleanup completes the turn and releases the lease',
    () async {
      final db = createTestDatabase();
      final browser = _ThrowingCleanupBrowser();
      addTearDown(() async {
        await browser.dispose();
        await db.close();
      });
      final conversations = ConversationRepositoryImpl(db);
      final lease = _ReleaseLease();
      final gateway = _BrowsingGateway(browser)..lease = lease;
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: ScriptedModel([textReply('done')]),
        gateway: gateway,
        browserSessions: browser,
      );
      addTearDown(facade.dispose);
      final chat = await conversations.createConversation(
        title: 'A',
        modelId: harnessModel.id,
        providerId: harnessModel.provider.name,
      );
      await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: true,
          text: 'browse',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await expectLater(gateway.completion!, completes);
      expect(lease.released, isTrue);
    },
  );

  test('chat A ends, then fresh chat B can browse', () async {
    final db = createTestDatabase();
    final browser = AgentBrowserSessionService(engine: _SingleViewEngine());
    addTearDown(() async {
      await browser.dispose();
      await db.close();
    });
    final conversations = ConversationRepositoryImpl(db);
    final facade = buildHarnessFacade(
      db: db,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: MessageRepositoryImpl(db),
      conversations: conversations,
      model: ScriptedModel([textReply('done')]),
      gateway: _BrowsingGateway(browser),
      browserSessions: browser,
    );
    final settled = Completer<void>();
    facade.onWorkSettled = () {
      if (!facade.hasActiveTurns && !settled.isCompleted) settled.complete();
    };
    final chat = await conversations.createConversation(
      title: 'A',
      modelId: harnessModel.id,
      providerId: harnessModel.provider.name,
    );
    await facade.send(
      RuntimeSendRequest(
        conversationId: chat.id,
        isNewConversation: true,
        text: 'browse',
        model: harnessModel,
        identity: db.localDataIdentity,
      ),
    );
    await settled.future;
    final next = await browser.openUrl(runId: 999, url: 'https://example.com');
    expect(next.isSuccess, isTrue, reason: next.errorType);
    facade.dispose();
  });
}
