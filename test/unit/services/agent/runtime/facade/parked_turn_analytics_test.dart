// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

import '../../../../../helpers/test_database.dart';
import '../../../analytics/metrics_test_support.dart';
import 'runtime_facade_harness.dart';

// A saved permission wait remains pending in the old graph, as when the
// process disappears. A fresh facade resumes from the database, never its RAM.
class _ParkingGateway extends CountingGateway {
  _ParkingGateway(this.runs, this.pauseCount);
  final AgentRunRepository runs;
  final int pauseCount;
  final pauses = [Completer<AgentPauseRecord>(), Completer<AgentPauseRecord>()];
  final abandoned = <Completer<KernelInvocationResult>>[];
  RuntimeTurnScope? latestScope;
  final abandonedScopes = <RuntimeTurnScope>[];

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    latestScope = request.turn;
    if (request.toolCallId.startsWith('pause-') &&
        request.turn.analytics != null &&
        abandoned.length < pauseCount &&
        request.toolCallId == 'pause-${abandoned.length}') {
      final index = abandoned.length;
      final release = Completer<KernelInvocationResult>();
      abandoned.add(release);
      abandonedScopes.add(request.turn);
      final arguments = Map<String, dynamic>.from(request.arguments);
      final digest = AgentPauseRepository.digestArguments(arguments);
      final pause = AgentPauseRecord(
        runId: request.turn.run.id,
        accountNamespace: 'guest',
        capability: request.kernelName,
        arguments: arguments,
        argumentsDigest: digest,
        payloadDigest: digest,
        permissionCategory: 'workspace_read',
        permissionScope: null,
        deadline: DateTime.now().add(const Duration(minutes: 5)),
        stepId: 1,
        toolCallId: '${request.toolCallId}#${request.invocationIndex}',
        continuation: request.pauseContinuation(),
      );
      await runs.pauses.save(pause);
      pauses[index].complete((await runs.pauses.get(pause.runId))!);
      return release.future;
    }
    return super.invoke(request);
  }
}

ScriptedReply _read(String id, {bool text = false}) =>
    () => Stream.value(
      StreamingChunk(
        content: text ? 'Visible before approval' : null,
        finishReason: 'tool_calls',
        toolCalls: [
          {
            'id': id,
            'function': {
              'name': 'read_file',
              'arguments': '{"path":"/chat/a"}',
            },
          },
        ],
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'analytics_platform_fix_applied': true,
    }),
  );

  for (final scenario in ['one pause', 'two pauses', 'tools across resume']) {
    test('parked turn measurements survive $scenario', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final sessions = DriftSessionStore(db);
      final messages = MessageRepositoryImpl(db);
      final conversations = ConversationRepositoryImpl(db);
      final chat = await conversations.createConversation(
        title: 'Measurements',
      );
      final count = scenario == 'two pauses' ? 2 : 1;
      final gateway = _ParkingGateway(runs, count);
      var now = DateTime.utc(2026, 11, 16);
      final events = <String>[];
      final measurements = <(Duration, int)>[];
      final pendingMetrics = <Future<void>>[];
      final metrics = EngagementAnalyticsService(
        analytics: MetricsAnalytics(),
        emitRemotely: true,
        authIdentity: () => null,
        clock: () => now,
        rpc: (_, parameters) async {},
        eventSink: (event, fields) => events.add(event.id),
      );
      addTearDown(metrics.dispose);
      await metrics.initialize();
      final graphs = <AgentRuntimeFacadeImpl>[];
      AgentRuntimeFacadeImpl graph(List<ScriptedReply> replies) {
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: ScriptedModel(replies),
          gateway: gateway,
          now: () => now,
          recordFeature: (_) {},
          firstTokenObserver: (route, provider, elapsed, prompt, tools) {
            measurements.add((elapsed, tools));
            pendingMetrics.add(
              metrics.recordFirstToken(
                route: route,
                provider: provider,
                elapsed: elapsed,
                promptTokens: prompt,
                toolCalls: tools,
              ),
            );
          },
        );
        graphs.add(facade);
        return facade;
      }

      final first = graph([
        if (scenario == 'tools across resume') _read('before'),
        _read('pause-0', text: scenario != 'tools across resume'),
      ]);
      final initialDone = first
          .watchTurn(chat.id)
          .firstWhere((state) => !state.active && state.lastStopReason != null);
      await first.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Read',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      final resumptions = <Future<void>>[];
      for (var index = 0; index < count; index++) {
        final pause = await gateway.pauses[index].future.timeout(
          const Duration(seconds: 10),
        );
        now = now.add(const Duration(seconds: 5));
        final resumed = graph(
          index + 1 < count
              ? [_read('pause-1', text: true)]
              : [_read('after'), textReply('Final answer')],
        );
        final token = AgentRunCancellationToken(
          runId: pause.runId,
          syncId: (await runs.getRun(pause.runId)).syncId!,
          localDataIdentity: db.localDataIdentity,
        );
        resumptions.add(
          resumed.resumeParked(
            RuntimeV2ResumeTicket(
              run: await runs.getRun(pause.runId),
              pause: pause,
              continuation: pause.continuation!,
              token: token,
              model: harnessModel,
              service: ScriptedModel([]),
            ),
          ),
        );
      }
      await resumptions.last.timeout(const Duration(seconds: 10));
      await Future.wait(pendingMetrics);
      // Capture before abandoning the old pending process graphs.
      final turnMeasurements = List.of(measurements);
      final turnEvents = events
          .where((event) => event == 'chat.turn.first_token')
          .length;
      final totalTools = gateway.latestScope!.analytics!.toolCalls;
      final turnBudget = (await SharedPreferences.getInstance()).getString(
        'analytics_agent_counter_first_token_agent',
      );
      if (scenario == 'two pauses') {
        for (var i = 0; i < 2; i++) {
          final fresh = graph([textReply('Next turn')]);
          final done = fresh
              .watchTurn(chat.id)
              .firstWhere(
                (state) => !state.active && state.lastStopReason != null,
              );
          await fresh.send(
            RuntimeSendRequest(
              conversationId: chat.id,
              isNewConversation: false,
              text: 'Next',
              model: harnessModel,
              identity: db.localDataIdentity,
            ),
          );
          await done;
        }
        await Future.wait(pendingMetrics);
      }
      // Cancel/release old in-memory waits only after the resumed run finished.
      for (final scope in gateway.abandonedScopes) {
        scope.token.cancel();
      }
      for (final release in gateway.abandoned) {
        release.completeError(const AgentRunCancelledException());
      }
      await initialDone.timeout(const Duration(seconds: 10));
      await Future.wait(resumptions);
      for (final facade in graphs) {
        facade.dispose();
      }
      if (scenario == 'tools across resume') {
        expect(turnMeasurements.single.$2, 3);
        expect(totalTools, 3);
        expect(turnMeasurements.single.$1, const Duration(seconds: 5));
      } else {
        if (scenario == 'two pauses') expect(turnBudget, '2026-11-16:1');
        expect(turnMeasurements, hasLength(1));
        expect(turnEvents, 1);
        if (scenario == 'two pauses') {
          expect(
            events.where((event) => event == 'chat.turn.first_token'),
            hasLength(3),
          );
        }
      }
    });
  }
}
