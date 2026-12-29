// SPDX-License-Identifier: MIT
// Native lifecycle diagnosis: no authored TOOL rows or extra USER interventions.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_turn_wait.dart';
import '../../../../../helpers/research_evaluation/evaluation_vision_url_bindings.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

class _Source extends PublicUrlFetchTransport {
  _Source(this.bytes);
  final List<int> bytes;
  int requests = 0;
  bool closed = false;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    // Resume can legitimately spend more than the old three seconds fetching.
    await Future<void>.delayed(const Duration(milliseconds: 3200));
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: Stream.value(bytes),
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
      close: () {
        closed = true;
      },
    );
  }
}

void main() {
  test(
    'native saved scoped permission approval delivers URL TOOL and next main request',
    () async {
      final source = _Source(await File('assets/icons/logo.png').readAsBytes());
      final requests = <Map<String, Object?>>[];
      final states = <Map<String, Object?>>[];
      final observations = <Map<String, Object?>>[];
      RuntimeTurnState? current;
      int? actualRun;
      String? failure;
      final h = await ResearchEvaluationHarness.create(
        supportsVision: true,
        runId: 'url-visible-static-approval',
        chatSettings: AgentChatSettings(
          autonomy: AgentAutonomyMode.askEveryTime,
        ),
        additionalExecutors: (deps) =>
            evaluationVisionUrlBindings(deps, transport: source),
        reasoner: (request) async {
          requests.add(request);
          return {
            'content': requests.length == 1 ? '' : 'Controlled complete.',
            'complete': requests.length > 1,
            'tool_calls': [
              if (requests.length == 1)
                {
                  'id': 'static-url-1',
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
        },
      );
      final chat = await h.createChat();
      final subscription = h.facade.watchTurn(chat).listen((state) {
        current = state;
        states.add({
          'active': state.active,
          'run_id': state.runId,
          'active_tools': state.activeToolNames,
          'stop_reason': state.lastStopReason?.name,
        });
        if (states.length > 32) states.removeAt(0);
      });
      Future<void> snapshot(String phase) async {
        final session = await h.sessions.getChatSession(chat);
        final run = actualRun ?? session?.activeTurnRunId;
        final scope = run == null ? null : h.contexts.lookup(run);
        final pause = run == null ? null : await h.runs.pauses.get(run);
        final rows = session == null
            ? const []
            : await h.sessions.activeMessages(session.id);
        observations.add({
          'phase': phase,
          'active_run_id': session?.activeTurnRunId,
          'session_id': session?.id,
          'session_uuid': session?.sessionUuid,
          'facade_active': current?.active,
          'waiting_capability': pause?.capability,
          'stop_reason': current?.lastStopReason?.name,
          'token_current': scope?.token.requestIsCurrent,
          'token_cancelled': scope?.token.isCancelled,
          'saved_pause': pause == null
              ? null
              : {
                  'run_id': pause.runId,
                  'tool_call_id': pause.toolCallId,
                  'capability': pause.capability,
                  'category': pause.permissionCategory,
                  'scope': pause.permissionScope,
                  'payload_digest': pause.payloadDigest,
                },
          'model_callbacks': requests.length,
          'model_request_count': h.model.requests.length,
          'source_requests': source.requests,
          'source_closed': source.closed,
          'rows': [
            for (final row in rows)
              {
                'id': row.id,
                'role': row.role.toString(),
                'tool_call_id': row.toolCallId,
                'tool_name': row.toolName,
                'outcome': row.display.outcome?.toString(),
                'effect': row.effect.toString(),
                'row_sha256': sha256
                    .convert(utf8.encode(jsonEncode(row.toJson())))
                    .toString(),
              },
          ],
        });
      }

      try {
        final sent = await h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text: 'Inspect the supplied URL image.',
            model: EvaluationTask.fromJson({
              'version': 1,
              'id': 'static-vision',
              'question': 'Controlled URL image.',
              'model_profile': {'supports_vision': true},
            }).model,
            identity: h.db.localDataIdentity,
          ),
        );
        expect(sent.status, RuntimeSendStatus.started);
        final pause = await waitForEvaluationPermission(h, chat);
        actualRun = pause.runId;
        await snapshot('saved_permission_before_grant');
        final update = await h.permissions.allowOnceForRun(
          runId: actualRun,
          category: AgentPermissionCategory.urlFetch,
          scope: pause.permissionScope,
        );
        expect(update.applied, true);
        observations.add({
          'phase': 'actual_grant',
          'applied': update.applied,
          'status': update.status.name,
          'run_id': actualRun,
          'scope': pause.permissionScope,
        });
        await waitForEvaluationTurnSettled(h, chat, actualRun);
        await snapshot('native_terminal_after_grant');
        expect(source.requests, 1);
        expect(requests, hasLength(2));
        expect(current?.lastStopReason, TurnStopReason.completed);
      } catch (error) {
        failure = error.runtimeType.toString();
        await snapshot('failed_or_stalled_after_grant');
        rethrow;
      } finally {
        final path =
            Platform.environment['UNBOUND_URL_STATIC_APPROVAL_RECEIPT'];
        if (path != null) {
          await File(path).writeAsString(
            '${const JsonEncoder.withIndent('  ').convert({'classification': failure == null ? 'native_static_approval_controlled' : 'held_native_vs_harness_static_approval', 'failure_type': failure, 'model_inference_calls': 0, 'png_sha256': sha256.convert(source.bytes).toString(), 'states': states, 'observations': observations})}\n',
          );
        }
        await h.facade.stop(chat);
        await subscription.cancel();
        await h.close();
      }
    },
  );
}
