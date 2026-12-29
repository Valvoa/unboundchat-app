// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_extract_executor.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';

import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_vision_url_bindings.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

// Controlled existing typed kernel refusal after a real local read; this is
// propagation qualification, not an actual provider-consent revocation.
class _RefuseAfterRead implements AgentCapabilityExecutor {
  _RefuseAfterRead(this.native);
  final AgentCapabilityExecutor native;
  @override
  AgentCapabilityDefinition get definition => native.definition;
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final read = await native.execute(call);
    if (read.hasError) return read;
    return const AgentCapabilityResult(
      data: {},
      error: 'Controlled native privacy refusal',
      admissionFailure: AiTransferAdmissionFailure.contextChanged,
    );
  }
}

class _ResumedSyntheticModel extends EvaluationModelService {
  _ResumedSyntheticModel({required super.reasoner, required super.runId});
  @override
  AiTransferClientAdmission? get consentAdmission => null;
}

// This is normal SQLite state reconstruction into a fresh facade, not OS death.
class _Documentation extends PublicUrlFetchTransport {
  _Documentation({this.image = false});
  final bool image;
  int requests = 0;
  int closes = 0;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      headerReader: (name) => name == HttpHeaders.contentTypeHeader
          ? (image ? 'image/png' : 'text/html')
          : null,
      body: Stream.value(
        image
            ? await File('assets/icons/logo.png').readAsBytes()
            : utf8.encode(
                '<html><title>SQLite documentation fixture</title><body><main>'
                '<h1>SQLite release documentation</h1><p>'
                'This local documentation fixture describes SQLite transactions. '
                'Read the documentation before changing a database.'
                '</p></main></body></html>',
              ),
      ),
      close: () => closes++,
    );
  }
}

Map<String, Object?> _reply({bool first = false, bool image = false}) => {
  'content': first ? '' : 'Documentation received.',
  'complete': !first,
  'tool_calls': [
    if (first)
      {
        'id': 'sqlite-documentation-call',
        'name': image ? 'vision_analyze' : 'web_extract',
        'arguments_json': jsonEncode({
          if (!image) 'urls': ['https://fixture.example/sqlite-documentation'],
          if (image)
            'image_url': 'https://fixture.example/sqlite-documentation',
          if (image) 'question': 'Inspect the fixture image.',
        }),
      },
  ],
  'usage': {'input_tokens': 1, 'output_tokens': 1, 'cached_input_tokens': 0},
};

List<String> _imageUrls(Object? value) {
  if (value is List) return value.expand(_imageUrls).toList();
  if (value is Map) {
    if (value['type'] == 'image_url') {
      return [(value['image_url'] as Map)['url'] as String];
    }
    return value.values.expand(_imageUrls).toList();
  }
  return [];
}

void main() {
  for (final mode in ['documentation', 'png', 'typed-refusal']) {
    final image = mode == 'png';
    final refusal = mode == 'typed-refusal';
    test(
      'fresh facade saved grant retains normal public result boundary $mode',
      () async {
        final proofRoot =
            Platform.environment['UNBOUND_SAVED_RESULT_PROOF_ROOT'];
        final proofDirectory = proofRoot == null
            ? null
            : Directory('$proofRoot/$mode');
        if (proofDirectory != null) {
          if (await FileSystemEntity.type(
                proofDirectory.path,
                followLinks: false,
              ) !=
              FileSystemEntityType.notFound) {
            throw StateError('proof_output_exists_before_dispatch');
          }
          await proofDirectory.create(recursive: true);
        }
        final originalRoot = await Directory.systemTemp.createTemp(
          'pause-source-',
        );
        final restoredRoot = await Directory.systemTemp.createTemp(
          'pause-restored-',
        );
        final source = _Documentation(image: image);
        ResearchEvaluationHarness? first;
        ResearchEvaluationHarness? restored;
        final seen = <Map<String, Object?>>[];
        StreamSubscription<RuntimeTurnState>? resumedLifecycle;
        try {
          first = await ResearchEvaluationHarness.create(
            root: originalRoot,
            runId: 'saved-result-before-snapshot',
            supportsVision: image,
            additionalExecutors: image
                ? (deps) => evaluationVisionUrlBindings(deps, transport: source)
                : refusal
                ? (deps) => [
                    _RefuseAfterRead(
                      RuntimeWebExtractExecutor(
                        contexts: deps.contexts,
                        files: () => deps.files,
                        extractorFactory: (spill) =>
                            WebExtractor(transport: source, spillWriter: spill),
                      ),
                    ),
                  ]
                : null,
            chatSettings: AgentChatSettings(
              autonomy: AgentAutonomyMode.askEveryTime,
            ),
            webExtractorFactory: (spill) =>
                WebExtractor(transport: source, spillWriter: spill),
            reasoner: (_) async => _reply(first: true, image: image),
          );
          final chat = await first.createChat();
          final sent = await first.facade.send(
            RuntimeSendRequest(
              conversationId: chat,
              isNewConversation: false,
              text: 'Read the SQLite documentation fixture.',
              model: EvaluationTask.fromJson({
                'version': 1,
                'id': 'saved-result-boundary',
                'question': 'Read the SQLite documentation fixture.',
                'model_profile': {'supports_vision': image},
              }).model,
              identity: first.db.localDataIdentity,
            ),
          );
          expect(sent.status, RuntimeSendStatus.started);
          final pauses = await first.db
              .select(first.db.agentPermissionPauses)
              .watch()
              .firstWhere((rows) => rows.isNotEmpty);
          final run = pauses.single.runId;
          final pause = (await first.runs.pauses.get(run))!;
          expect(
            pause.capability,
            image ? 'v2_vision_analyze_url' : 'v2_web_extract_url',
          );
          expect(source.requests, 0);
          await first.db.customStatement('VACUUM INTO ?', [
            '${restoredRoot.path}/evaluation.sqlite',
          ]);
          await first.close(keepRoot: true);
          expect(first.isRetired, true);
          first = null;
          restored = await ResearchEvaluationHarness.create(
            root: restoredRoot,
            runId: 'saved-result-after-snapshot',
            supportsVision: image,
            additionalExecutors: image
                ? (deps) => evaluationVisionUrlBindings(deps, transport: source)
                : refusal
                ? (deps) => [
                    _RefuseAfterRead(
                      RuntimeWebExtractExecutor(
                        contexts: deps.contexts,
                        files: () => deps.files,
                        extractorFactory: (spill) =>
                            WebExtractor(transport: source, spillWriter: spill),
                      ),
                    ),
                  ]
                : null,
            chatSettings: AgentChatSettings(
              autonomy: AgentAutonomyMode.askEveryTime,
            ),
            webExtractorFactory: (spill) =>
                WebExtractor(transport: source, spillWriter: spill),
            reasoner: (request) async {
              seen.add(request);
              return _reply();
            },
          );
          expect(
            (await restored.runs.pauses.get(run))?.payloadDigest,
            pause.payloadDigest,
          );
          final resumedModel = _ResumedSyntheticModel(
            runId: 'saved-result-resumed-local-model',
            reasoner: (request) async {
              seen.add(request);
              return _reply();
            },
          );
          restored.orchestrator.runtimeV2ModelResolver = (_) async =>
              resumedModel;
          final settled = Completer<void>();
          final resumedFacade = restored.facade;
          resumedFacade.onWorkSettled = () {
            if (!resumedFacade.hasActiveTurns && !settled.isCompleted) {
              settled.complete();
            }
          };
          final terminalObserved = Completer<RuntimeTurnState>();
          // Idle facades may discard unobserved terminal snapshots. Subscribe
          // before granting, so even a fully settled resume remains observable.
          resumedLifecycle = restored.facade.watchTurn(chat).listen((state) {
            if (!state.active &&
                state.lastStopReason != null &&
                !terminalObserved.isCompleted) {
              terminalObserved.complete(state);
            }
          });
          final grant = await restored.permissions.allowOnceForRun(
            runId: run,
            category: AgentPermissionCategory.urlFetch,
            scope: pause.permissionScope,
          );
          expect(grant.applied, true);
          await restored.orchestrator.recheckPermissionWaits();
          // Force the fast-resume ordering instead of depending on scheduler
          // load to let the turn finish before the test inspects its result.
          await settled.future;
          final terminal = await terminalObserved.future.timeout(
            const Duration(seconds: 3),
          );
          expect(seen, hasLength(refusal ? 0 : 1));
          expect(source.requests, 1);
          expect(source.closes, 1);
          final session = (await restored.sessions.getChatSession(chat))!;
          final tool = (await restored.sessions.activeMessages(
            session.id,
          )).singleWhere((row) => row.role == SessionRole.tool);
          expect(tool.toolCallId, 'sqlite-documentation-call');
          final text = (tool.content.first as SessionTextPart).text;
          if (!image && !refusal) {
            expect(text, contains('SQLite release documentation'));
          }
          if (!image) {
            expect(
              text,
              startsWith('<untrusted_tool_result source="web_extract">'),
            );
            expect(text, contains('</untrusted_tool_result>'));
          } else {
            expect(
              (jsonDecode(text) as Map)['question'],
              'Inspect the fixture image.',
            );
          }
          if (refusal) {
            expect(tool.display.outcome, SessionToolOutcome.error);
            expect(
              tool.display.extra['privacyAdmissionFailure'],
              'contextChanged',
            );
            expect(terminal.lastStopReason, TurnStopReason.consentBlocked);
          } else {
            final messages =
                (seen.single['payload'] as Map)['messages'] as List;
            final physicalTool = messages.cast<Map>().singleWhere(
              (m) => m['role'] == 'tool',
            );
            if (!image) {
              expect(physicalTool['content'], text);
            } else {
              expect(tool.content.whereType<SessionImagePart>(), hasLength(1));
              final imageUrls = _imageUrls(messages);
              expect(imageUrls, hasLength(1));
              final actual = base64Decode(imageUrls.single.split(',').last);
              final png = await File('assets/icons/logo.png').readAsBytes();
              expect(
                sha256.convert(actual).toString(),
                sha256.convert(png).toString(),
              );
            }
          }
          expect(tool.display.outcome, isNotNull);
          expect(await restored.runs.pauses.get(run), isNull);
          await restored.close(keepRoot: true);
          expect(restored.isRetired, true);
          if (proofDirectory != null) {
            await File('${proofDirectory.path}/receipt.json').writeAsString(
              jsonEncode({
                'mode': mode,
                'actual_run_id': run,
                'saved_pause_call_id': pause.toolCallId,
                'saved_pause_digest': pause.payloadDigest,
                'public_tool_call_id': tool.toolCallId,
                'source_fetches': source.requests,
                'source_closes': source.closes,
                'next_model_requests': seen.length,
                'actual_main_request_sha256': seen.isEmpty
                    ? null
                    : sha256
                          .convert(utf8.encode(jsonEncode(seen.single)))
                          .toString(),
                'persisted_tool_row_sha256': sha256
                    .convert(utf8.encode(jsonEncode(tool.toJson())))
                    .toString(),
                'tool_display': {
                  'outcome': tool.display.outcome?.name,
                  'extra': tool.display.extra,
                },
                'terminal_reason': terminal.lastStopReason?.name,
                'original_graph_retired': true,
                'fresh_graph_retired': restored.isRetired,
                'inference_calls': 0,
                'scope':
                    'normal SQLite saved-state reconstruction; no OS process death or provider-consent revocation claim',
              }),
            );
          }
          restored = null;
        } finally {
          await resumedLifecycle?.cancel();
          await first?.close(keepRoot: true);
          await restored?.close(keepRoot: true);
          await originalRoot.delete(recursive: true);
          await restoredRoot.delete(recursive: true);
        }
      },
    );
  }
}
