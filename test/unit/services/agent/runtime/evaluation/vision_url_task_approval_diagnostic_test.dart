// SPDX-License-Identifier: MIT
// Diagnostic of the generic driver; native permission logic remains unchanged.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_vision_url_bindings.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';
import '../research/budget_clock.dart';

class _Source extends PublicUrlFetchTransport {
  _Source(this.bytes);
  final List<int> bytes;
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: Stream.value(bytes),
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
      close: () {},
    );
  }
}

class _Replies extends AtomicEvaluationReasoner {
  _Replies(super.directory);
  final calls = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    calls.add(request);
    return {
      'content': calls.length == 1 ? '' : 'Controlled complete.',
      'complete': calls.length > 1,
      'tool_calls': [
        if (calls.length == 1)
          {
            'id': 'task-static-url-1',
            'name': 'vision_analyze',
            'arguments_json': jsonEncode({
              'image_url': 'https://fixture.example/image.png',
              'question': 'Inspect the supplied image.',
            }),
          },
      ],
      'usage': {
        'input_tokens': 1,
        'output_tokens': 1,
        'cached_input_tokens': 0,
      },
    };
  }
}

void main() {
  test(
    'generic Task actual saved URL approval reaches TOOL main and terminal',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'generic-url-approval-',
      );
      final replies = _Replies(directory);
      final source = _Source(await File('assets/icons/logo.png').readAsBytes());
      ResearchEvaluationDependencies? dependencies;
      final observations = <Map<String, Object?>>[];
      String? failure;
      Map<String, Object?>? measured;
      var savedPauses = 0;
      final clock = BudgetClock();
      final startedAt = clock.now;
      late Timer deadline;
      try {
        measured = await runEvaluationTask(
          // The six-second task budget remains enforced on logical time;
          // SQLite/image I/O must not spend it on host descheduling.
          elapsedTime: () => clock.now.difference(startedAt),
          deadlineTimer: (duration, callback) {
            expect(duration, const Duration(seconds: 6));
            return deadline = clock.timer(duration, callback);
          },
          // Observe the saved intent in the control path before it is granted.
          // A parallel SQL poll can miss the pause and competes with resume I/O.
          beforePermissionControl: (pause) async {
            final deps = dependencies!;
            final current = await deps.runs.pauses.get(pause.runId);
            expect(current, isNotNull);
            expect(pause.sameResumeIntent(current!), isTrue);
            expect(pause.permissionCategory, 'url_fetch');
            expect(pause.capability, 'v2_vision_analyze_url');
            expect(source.calls, 0);
            expect(replies.calls, hasLength(1));
            final run = await deps.runs.getRun(pause.runId);
            final permission = AgentPermissionState.fromRunMetadata(
              deps.runs.decodeMetadata(run.metadata),
            );
            final scope = deps.contexts.lookup(run.id);
            final rows = await deps.db
                .select(deps.db.agentSessionMessages)
                .get();
            observations.add({
              'run_id': run.id,
              'run_status': run.status.toString(),
              'token_current': scope?.token.requestIsCurrent,
              'token_cancelled': scope?.token.isCancelled,
              'source_calls': source.calls,
              'model_calls': replies.calls.length,
              'pause': {
                'tool_call_id': pause.toolCallId,
                'category': pause.permissionCategory,
                'capability': pause.capability,
                'scope': pause.permissionScope,
                'payload_digest': pause.payloadDigest,
              },
              'pending': [
                for (final request in permission.pendingRequests)
                  {
                    'category': request.category.jsonName,
                    'scope': request.scope,
                  },
              ],
              'rows': [
                for (final row in rows)
                  {
                    'id': row.id,
                    'role': row.role,
                    'tool_call_id': row.toolCallId,
                    'tool_name': row.toolName,
                    'content_sha256': sha256
                        .convert(utf8.encode(row.contentJson))
                        .toString(),
                  },
              ],
            });
            savedPauses++;
          },
          task: EvaluationTask.fromJson({
            'version': 1,
            'id': 'generic-url-static-diagnostic',
            'question': 'Controlled image route.',
            'autonomy': 'ask_every_time',
            'model_profile': {'supports_vision': true},
            'budgets': {'seconds': 6, 'model_calls': 2},
            'source_routes': [
              {'url': 'https://fixture.example/image.png', 'body': ''},
            ],
            'permission_controls': [
              {
                'kind': 'allow_once',
                'trigger': 'permission_pause',
                'category': 'url_fetch',
                'match': {
                  'capability': 'v2_vision_analyze_url',
                  'arguments': {
                    'url': 'https://fixture.example/image.png',
                    'question': 'Inspect the supplied image.',
                  },
                },
              },
            ],
          }),
          transport: replies,
          additionalExecutors: (deps) {
            dependencies = deps;
            return evaluationVisionUrlBindings(deps, transport: source);
          },
        );
        expect(savedPauses, 1);
        expect(source.calls, 1);
        expect(replies.calls, hasLength(2));
        final controls = (measured['control_receipts'] as List).cast<Map>();
        expect(controls, hasLength(1));
        expect(controls.single['permission_update_applied'], isTrue);
        expect((measured['lifecycle'] as Map)['stop_reason'], 'completed');
        final messages =
            ((replies.calls.last['payload'] as Map)['messages'] as List)
                .whereType<Map>();
        expect(
          messages.lastWhere(
            (message) => message['role'] == 'tool',
          )['tool_call_id'],
          'task-static-url-1',
        );
        expect(deadline.isActive, isFalse);
      } catch (error) {
        failure = error.runtimeType.toString();
        rethrow;
      } finally {
        final path = Platform.environment['UNBOUND_URL_TASK_APPROVAL_RECEIPT'];
        if (path != null) {
          await File(path).writeAsString(
            '${const JsonEncoder.withIndent('  ').convert({'classification': failure == null ? 'generic_task_static_approval_controlled' : 'held_generic_task_static_approval', 'failure_type': failure, 'observations': observations, 'control_receipts': measured?['control_receipts'], 'source_calls': source.calls, 'model_calls': replies.calls.length, 'model_inference_calls': 0})}\n',
          );
        }
        await directory.delete(recursive: true);
      }
    },
    // The six-second behavior budget above uses logical time. This watchdog
    // detects hangs only; real SQLite/image I/O can exceed 30s on a busy host.
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
