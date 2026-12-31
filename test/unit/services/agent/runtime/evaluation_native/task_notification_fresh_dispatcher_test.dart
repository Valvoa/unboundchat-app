// SPDX-License-Identifier: MIT
// Production dispatcher restart-entrypoint seam only, not process recovery.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/device_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_extract_executor.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';
import '../../../../../helpers/research_evaluation/evaluation_tool_binding_turn.dart';

// All native arguments, calls, definitions and results remain unchanged. Only
// delivery of the executed result to the original live adapter is held.
class _NativeReturnGate implements AgentCapabilityExecutor {
  _NativeReturnGate(this.native, {this.observeAt = 1});
  final AgentCapabilityExecutor native;
  final int observeAt;
  int count = 0;
  final observed = Completer<AgentCapabilityResult>();
  final release = Completer<void>();
  @override
  AgentCapabilityDefinition get definition => native.definition;
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final result = await native.execute(call);
    if (++count == observeAt) {
      observed.complete(result);
      await release.future;
    }
    return result;
  }
}

class _FrozenPages extends PublicUrlFetchTransport {
  _FrozenPages(this.largeHistory, {this.earlierElision = false});
  final bool earlierElision;
  final bool largeHistory;
  final fetched = <String>[];
  static final urls = List.generate(
    4,
    (i) => 'https://source${i + 1}.example.org/page',
  );
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    final url = uri.toString();
    if (!urls.contains(url)) throw StateError('Undeclared frozen route');
    fetched.add(url);
    final index = urls.indexOf(url);
    final filler = earlierElision && index < 2
        ? 'x' * 11500
        : largeHistory && index < 3
        ? 'x' * (index == 2 ? 11500 : 3000)
        : 'Bounded original page.';
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: Stream.value(utf8.encode('Native source $url\n$filler')),
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'text/plain' : null,
      close: () {},
    );
  }
}

/// Upper bound for a state that real SQLite work must still produce. It is not
/// a latency assertion: a merge-gate host was measured standing almost still
/// for 33 seconds while these cases ran.
const _stateLimit = Duration(seconds: 60);

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUpAll(AndroidFlutterLocalNotificationsPlugin.registerWith);
  for (final scenario in [
    'task',
    'web',
    'web_history_cap',
    'web_earlier_elision',
  ]) {
    final web = scenario != 'task';
    final capped = scenario == 'web_history_cap';
    final elided = scenario == 'web_earlier_elision';
    final pausedIndex = web ? 2 : 0;
    test(
      'fresh production dispatcher $scenario preserves resumed index and bounded history',
      () async {
        final outputRoot =
            Platform.environment['UNBOUND_TASK_DISPATCHER_OUTPUT'];
        final output = outputRoot == null ? null : '$outputRoot-$scenario';
        if (output != null) {
          if (await FileSystemEntity.type(output, followLinks: false) !=
              FileSystemEntityType.notFound) {
            throw StateError('Output exists; dispatch refused');
          }
          await Directory(output).create();
        }
        final previous = FlutterLocalNotificationsPlatform.instance;
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        AndroidFlutterLocalNotificationsPlugin.registerWith();
        var schedules = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, (call) async {
              if (call.method == 'canScheduleExactNotifications' ||
                  call.method == 'requestExactAlarmsPermission') {
                return false;
              }
              if (call.method == 'initialize') return true;
              if (call.method == 'pendingNotificationRequests') {
                return <Object>[];
              }
              if (call.method == 'zonedSchedule') {
                schedules++;
                return null;
              }
              throw StateError('Unexpected native reminder method');
            });
        final reminders = AgentReminderService(
          channelName: () => 'Controlled dispatcher',
          channelDescription: () => 'Synthetic OS sink',
          notifications: FlutterLocalNotificationsPlugin(),
          platform: TargetPlatform.android,
          notificationPermissionStatus: () async => true,
          requestNotificationPermission: () async => true,
        );
        final pages = _FrozenPages(capped, earlierElision: elided);
        late _NativeReturnGate gate;
        late EvaluationComposedGraph graph;
        RuntimeTurnScope? actualScope;
        String? id;
        var calls = 0;
        final args = <String, Object?>{};
        final h = await ResearchEvaluationHarness.create(
          runId: 'task-fresh-dispatcher-native',
          nativePermissionPreview: true,
          beforeReasonerRequest: (request, turn) async {
            expect(turn, isNotNull);
            actualScope = turn!.scope;
          },
          reminders: reminders,
          chatSettings: AgentChatSettings(
            autonomy: AgentAutonomyMode.askEveryTime,
          ),
          webExtractorFactory: web
              ? (writer) => WebExtractor(transport: pages, spillWriter: writer)
              : null,
          additionalExecutors: (deps) => [
            gate = _NativeReturnGate(
              web
                  ? RuntimeWebExtractExecutor(
                      contexts: deps.contexts,
                      files: () => deps.files,
                      extractorFactory: (writer) =>
                          WebExtractor(transport: pages, spillWriter: writer),
                    )
                  : RuntimeTasksExecutor(
                      DriftTasksRepository(deps.db, reminders: reminders),
                      deps.contexts,
                    ),
              observeAt: pausedIndex + 1,
            ),
          ],
          postCompose: (g, cleanup) async {
            graph = g;
          },
          reasoner: (request) async {
            calls++;
            actualScope = evaluationToolBindingTurn!.scope;
            if (web) {
              args['urls'] = _FrozenPages.urls;
              args['char_limit'] = 12000;
            } else {
              args['operations'] = [
                {
                  'action': 'update',
                  'id': id,
                  'title': 'Updated through restarted dispatcher',
                },
              ];
            }
            return {
              'content': '',
              'complete': false,
              'tool_calls': [
                {
                  'name': web ? 'web_extract' : 'tasks',
                  'arguments_json': jsonEncode(args),
                },
              ],
            };
          },
        );
        int? run;
        int? chatId;
        Object? restartError;
        StackTrace? restartStack;
        Future<AgentPauseRecord> pending(
          String category, {
          String? exceptCallId,
        }) async {
          final deadline = DateTime.now().add(_stateLimit);
          while (DateTime.now().isBefore(deadline)) {
            if (restartError != null) {
              Error.throwWithStackTrace(restartError!, restartStack!);
            }
            if (chatId != null) {
              final session = await h.sessions.getChatSession(chatId);
              run = session?.activeTurnRunId ?? run;
            }
            if (run != null) {
              final pause = await h.runs.pauses.get(run!);
              if (pause != null &&
                  pause.permissionCategory == category &&
                  pause.toolCallId != exceptCallId) {
                return pause;
              }
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          throw StateError('Expected actual saved permission pause missing');
        }

        AgentPauseRecord? second;
        Future<Object?>? resumed;
        try {
          if (!web) {
            final at = DateTime.now().add(const Duration(days: 2));
            final seed = await DriftTasksRepository(h.db, reminders: reminders)
                .apply([
                  TaskCreate(
                    title: 'Existing reminder',
                    dueAt: at,
                    remindAt: at,
                  ),
                ], actor: TaskActor.user);
            expect(seed.success, true);
            id = seed.changed.single.uuid;
          }
          schedules = 0;
          final before = (await h.db.select(h.db.tasks).get())
              .map((r) => r.toJson())
              .toList();
          final chat = await h.createChat();
          chatId = chat;
          final start = await h.facade.send(
            RuntimeSendRequest(
              conversationId: chat,
              isNewConversation: false,
              text: 'Update the controlled reminder title.',
              model: evaluationModel,
              identity: h.db.localDataIdentity,
            ),
          );
          expect(start.status, RuntimeSendStatus.started);
          late AgentPauseRecord first;
          final firstCategory = web
              ? AgentPermissionCategory.urlFetch
              : AgentPermissionCategory.memoryWrite;
          String? priorCallId;
          for (var index = 0; index <= pausedIndex; index++) {
            first = await pending(
              firstCategory.jsonName,
              exceptCallId: priorCallId,
            );
            priorCallId = first.toolCallId;
            expect(first.continuation!['invocationIndex'], index);
            expect(first.capability, gate.definition.name);
            expect(
              (await h.db.select(h.db.tasks).get())
                  .map((r) => r.toJson())
                  .toList(),
              before,
            );
            expect(schedules, 0);
            final firstGrant = await h.permissions.allowOnceForRun(
              runId: run!,
              category: firstCategory,
              scope: first.permissionScope,
            );
            expect(firstGrant.applied, true);
          }
          final nativeResult = await gate.observed.future.timeout(_stateLimit);
          if (web) {
            expect(nativeResult.hasError, false);
            expect(nativeResult.data['url'], _FrozenPages.urls[pausedIndex]);
            expect(pages.fetched, hasLength(3));
          } else {
            expect(nativeResult.error, taskNotificationAuthorityRequired);
            expect(
              nativeResult.data['error_type'],
              taskNotificationAuthorityRequired,
            );
          }
          expect(
            (await h.db.select(h.db.tasks).get())
                .map((r) => r.toJson())
                .toList(),
            before,
          );
          if (capped) {
            final preceding =
                first.continuation!['earlierInvocationResults'] as List;
            expect(preceding, hasLength(2));
            expect(jsonEncode(preceding).length, lessThanOrEqualTo(16000));
            expect(
              jsonEncode([
                ...preceding,
                {'kernelName': gate.definition.name, 'data': nativeResult.data},
              ]).length,
              greaterThan(16000),
            );
          }
          final scope = actualScope!;
          final freshStore = DriftSessionStore(h.db);
          final persisted = (await freshStore.getSession(scope.session.id))!;
          expect(persisted.sessionUuid, scope.session.sessionUuid);
          expect(persisted.activeTurnRunId, run);
          expect(
            persisted.frozenPrompt!.fingerprint,
            first.continuation!['promptFingerprint'],
          );
          final rows = await freshStore.activeMessages(persisted.id);
          final assistant = rows.singleWhere(
            (r) => r.id == first.continuation!['assistantRowId'],
          );
          final call = assistant.toolCalls.singleWhere(
            (c) => c.id == first.continuation!['toolCallId'],
          );
          expect(jsonDecode(call.argumentsJson), args);
          final restored = h.registry.restore(persisted.frozenPrompt!.surface);
          expect(
            restored.resolve(call.name)!.kernelNames,
            scope.surface.resolve(call.name)!.kernelNames,
          );
          final freshScope = RuntimeTurnScope(
            run: scope.run,
            session: persisted,
            kind: scope.kind,
            model: scope.model,
            workspace: scope.workspace,
            token: scope.token,
            surface: restored,
            skillLedger: scope.skillLedger,
            skillViews: scope.skillViews,
            memoryApplier: scope.memoryApplier,
            trustedUrlFetchHosts: scope.trustedUrlFetchHosts,
            attended: scope.attended,
            skillActor: scope.skillActor,
            userRequestedSkillEdit: scope.userRequestedSkillEdit,
            privateChat: scope.privateChat,
            projectId: scope.projectId,
            settings: scope.settings,
            learningJobId: scope.learningJobId,
            skillRepository: scope.skillRepository,
          );
          final dispatcher = RuntimeToolDispatcherImpl(
            registry: h.registry,
            gateway: graph.gateway,
            store: freshStore,
            files: h.files,
          );
          // Exact executed native result, with gateway metadata derived from the
          // actual executor observation. No result/error/data substitution.
          final pausedResult = KernelInvocationResult(
            kernelName: gate.definition.name,
            result: nativeResult,
            purity: gate.definition.purity,
            dispatched: true,
          );
          resumed = dispatcher
              .completeAfterRestart(
                freshScope,
                toolCallId: call.id,
                toolName: call.name,
                arguments: args,
                pausedInvocationIndex: pausedIndex,
                pausedResult: pausedResult,
                earlierInvocationResults:
                    (first.continuation!['earlierInvocationResults'] as List)
                        .cast<Map>()
                        .map((m) => m.cast<String, Object?>())
                        .toList(),
              )
              .then<Object?>(
                (value) => value,
                onError: (Object error, StackTrace stack) {
                  restartError = error;
                  restartStack = stack;
                  return null;
                },
              );
          final secondCategory = web
              ? AgentPermissionCategory.urlFetch
              : AgentPermissionCategory.deviceNotification;
          second = await pending(
            secondCategory.jsonName,
            exceptCallId: web ? first.toolCallId : null,
          );
          expect(
            second.capability,
            web ? gate.definition.name : 'v2_tasks_with_notifications',
          );
          expect(
            (await h.db.select(h.db.tasks).get())
                .map((r) => r.toJson())
                .toList(),
            before,
          );
          expect(schedules, 0);
          if (output != null) {
            await File('$output/actual-secondary-pause.json').writeAsString(
              jsonEncode({
                'scope': 'fresh dispatcher entrypoint only; no process death',
                'first_pause': first.continuation,
                'second_pause': second.continuation,
                'first_call_id': first.toolCallId,
                'second_call_id': second.toolCallId,
                'native_result': {
                  'error': nativeResult.error,
                  'data': nativeResult.data,
                },
                'rows_unchanged_before_second_grant': true,
                'OS_effects_before_second_grant': schedules,
                'fresh_store_session_uuid': persisted.sessionUuid,
                'source_model_calls': calls,
              }),
            );
          }
          final grant = await h.permissions.allowOnceForRun(
            runId: run!,
            category: secondCategory,
            scope: second.permissionScope,
          );
          expect(grant.applied, true);
          final outcome = await resumed.timeout(_stateLimit);
          if (restartError != null) {
            Error.throwWithStackTrace(restartError!, restartStack!);
          }
          expect(outcome, isNotNull);
          if (web) {
            expect(pages.fetched, _FrozenPages.urls);
            final result =
                jsonDecode((outcome as dynamic).content as String) as Map;
            final resultPages = result['results'] as List;
            expect(
              resultPages.map((p) => (p as Map)['url']).toList(),
              _FrozenPages.urls,
            );
            if (elided) {
              expect(result['partial_after_restart'], true);
              expect(result['earlier_results_not_retained'], 1);
              expect(
                (resultPages[1] as Map)['status'],
                'unknown_after_restart',
              );
              expect(
                (resultPages[1] as Map)['error_type'],
                'earlier_result_not_retained',
              );
              expect((resultPages[1] as Map).containsKey('content'), false);
              expect(
                (outcome as dynamic).outcome,
                isNot(SessionToolOutcome.ok),
              );
            } else {
              expect(result.containsKey('partial_after_restart'), false);
            }
            expect(schedules, 0);
          } else {
            expect(
              (await h.db.select(h.db.tasks).get()).single.title,
              'Updated through restarted dispatcher',
            );
            expect(schedules, 1);
          }
          expect(calls, 1);
        } finally {
          // Cancel before releasing old delivery: the original live adapter must
          // never produce a second effect independently of this seam control.
          actualScope?.token.cancel();
          if (!gate.release.isCompleted) gate.release.complete();
          await h.close();
          if (resumed != null) await resumed;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_channel, null);
          FlutterLocalNotificationsPlatform.instance = previous;
          debugDefaultTargetPlatformOverride = null;
        }
        if (restartError != null) {
          Error.throwWithStackTrace(restartError!, restartStack!);
        }
        expect(
          second.continuation!['invocationIndex'],
          pausedIndex + 1,
          reason: 'Fresh dispatcher must not reuse resumed index zero',
        );
        expect(second.toolCallId, endsWith('#${pausedIndex + 1}'));
        final earlier =
            second.continuation!['earlierInvocationResults'] as List;
        expect(earlier, hasLength(capped || elided ? 2 : pausedIndex + 1));
        expect(jsonEncode(earlier).length, lessThanOrEqualTo(16000));
        expect((earlier.last as Map)['kernelName'], gate.definition.name);
        if (!web) {
          expect(
            (earlier.last as Map)['error'],
            taskNotificationAuthorityRequired,
          );
        }
        if (web) {
          expect(
            (earlier.last as Map)['data']['url'],
            _FrozenPages.urls[capped ? 1 : pausedIndex],
          );
        }
      },
      // Above _stateLimit, so a missing state reports itself by name.
      timeout: const Timeout(Duration(seconds: 90)),
    );
  }
}
