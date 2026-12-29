// SPDX-License-Identifier: MIT
// Scripted zero-inference plumbing, not OCR/annotation factual quality.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show ChatMessage, ImageAttachment;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import '../../../../../helpers/research_evaluation/evaluation_ocr_ui_bindings.dart';
import '../../../../../helpers/research_evaluation/evaluation_context_compressor.dart';
import '../../../../../helpers/research_evaluation/evaluation_tool_binding_contract.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

class _ConsentMemory implements AiTransferConsentPersistence {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _OwnedPaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _OwnedPaths(this.root);
  final Directory root;
  Future<String> path(String child) async =>
      (await Directory('${root.path}/$child').create(recursive: true)).path;
  @override
  Future<String?> getApplicationSupportPath() => path('support');
  @override
  Future<String?> getTemporaryPath() => path('tmp');
  @override
  Future<String?> getApplicationDocumentsPath() => path('documents');
  @override
  Future<String?> getApplicationCachePath() => path('cache');
}

List<String> _images(Object? value) {
  if (value is List) return value.expand(_images).toList();
  if (value is Map) {
    if (value['type'] == 'image_url') {
      return [(value['image_url'] as Map)['url'] as String];
    }
    return value.values.expand(_images).toList();
  }
  return [];
}

void main() {
  late Directory root;
  late PathProviderPlatform previous;
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp('native-ocr-ui-');
    previous = PathProviderPlatform.instance;
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _OwnedPaths(root);
  });
  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });
  test(
    'unknown auxiliary provenance and HTTP refuse without own model request',
    () async {
      expect(evaluationAuxiliaryPhaseIsCurrent('aux_ocr'), false);
      expect(evaluationAuxiliaryPhaseIsCurrent('aux_ui'), false);
      expect(evaluationAuxiliaryPhaseIsCurrent('forged'), false);
      await expectLater(
        EvaluationOcrHttpRefusal().fetch(
          RequestOptions(path: 'https://openrouter.ai/api/v1/models'),
          null,
          null,
        ),
        throwsStateError,
      );
    },
  );

  test('forged auxiliary phases cannot use a trusted compression boolean', () {
    final contract = EvaluationToolBindingContract.fromQualification({
      'tool_binding_contract': 'full_advertised_surface_v1',
    })!;
    const manifest = FrozenToolSurfaceManifest(
      tools: [],
      serverTools: [],
      aliases: {},
    );
    for (final phase in ['aux_ocr', 'aux_ui', 'forged']) {
      expect(
        () => contract.admit(
          manifest: manifest,
          actualScopeManifest: manifest,
          definitions: const [],
          outgoingTools: const [],
          sessionProvenance: const {},
          configuration: const {},
          requestKind: phase,
          trustedAuxiliaryPhase: true,
        ),
        throwsA(isA<EvaluationToolBindingFailure>()),
      );
    }
  });

  for (final control in [
    'ocr',
    'ui',
    'consent_denied',
    'malformed',
    'stop',
    'project_ocr',
    'project_ui',
    'project_consent_denied',
    'project_stop',
    'project_permission_denied',
    'project_revision_changed',
  ]) {
    final projectSource = control.startsWith('project_');
    final scenario = projectSource ? control.substring(8) : control;
    final sourcePath = projectSource
        ? '/project/source.png'
        : '/chat/source.png';
    test(
      'actual native $control binds source and admitted auxiliary lifecycle',
      () async {
        late ResearchEvaluationHarness h;
        late AiTransferConsentService consent;
        late EvaluationOcrOwnTransport adapter;
        late AiTransferConsentScope ownScope;
        late AiTransferConsentOperation operation;
        final auxiliaryEntered = Completer<void>();
        final heldReply = Completer<Map<String, Object?>>();
        final captured = <Map<String, Object?>>[];
        final nativeKinds = <String>[];
        Zone? auxiliaryZone;
        var sourceAuthorityIntervened = false;
        final hCreated = await ResearchEvaluationHarness.create(
          root: Directory('${root.path}/runner')..createSync(),
          runId: 'native-own-$control',
          supportsVision: true,
          chatSettings:
              scenario == 'permission_denied' || scenario == 'revision_changed'
              ? AgentChatSettings(autonomy: AgentAutonomyMode.askEveryTime)
              : null,
          beforeReasonerRequest: (request, actualTurn) async {
            expect(actualTurn, isNotNull);
            actualTurn!.scope.token.requirePrivacyCurrent();
            final payload = request['payload'] as Map;
            final kind = payload['request_kind'] as String;
            nativeKinds.add(kind);
            if (kind != 'main') {
              expect(kind, scenario == 'ui' ? 'aux_ui' : 'aux_ocr');
              expect(evaluationAuxiliaryPhaseIsCurrent(kind), true);
              auxiliaryZone = Zone.current;
              if (scenario == 'ocr') {
                for (final forged in ['source', 'operation']) {
                  await expectLater(
                    adapter
                        .streamMessage(
                          modelId: actualTurn.scope.model.id,
                          messages: [
                            ChatMessage(
                              role: 'user',
                              content: 'Controlled mutation.',
                              images: [
                                ImageAttachment(
                                  base64Data: base64Encode(
                                    forged == 'source'
                                        ? [1, 2, 3]
                                        : await File(
                                            'assets/icons/logo.png',
                                          ).readAsBytes(),
                                  ),
                                  mimeType: 'image/png',
                                ),
                              ],
                            ),
                          ],
                          transferPurpose: AiTransferPurpose.ocr,
                          transferOperation: forged == 'operation'
                              ? consent.beginOperation()
                              : operation,
                          requestIsCurrent: () =>
                              actualTurn.scope.token.requestIsCurrent,
                        )
                        .toList(),
                    throwsStateError,
                  );
                }
              }
              expect(payload['tools'], isEmpty);
            }
          },
          additionalExecutors: (deps) {
            consent = AiTransferConsentService(
              identity: deps.db.localDataIdentity,
              store: AiTransferConsentStore(_ConsentMemory()),
              identityIsCurrent: () => true,
            )..configure('evaluation-own-ocr-v1');
            ownScope = AiTransferConsentScope(
              destination: 'own-token-controlled-reasoner',
              purpose: AiTransferPurpose.ocr,
              data: {
                AiTransferData.text,
                AiTransferData.instructions,
                AiTransferData.image,
              },
              disclosureRevision: 1,
              configurationGeneration: 'evaluation-own-ocr-v1',
              recipients: [
                AiTransferRecipient(
                  id: 'controlled-own-token',
                  name: 'Controlled own reasoner',
                ),
              ],
            );
            adapter = EvaluationOcrOwnTransport(
              model: () => h.model,
              admission: AiTransferClientAdmission(
                service: consent,
                authorityIsCurrent: () async => true,
              ),
              ownScope: ownScope,
            );
            return evaluationOcrUiBindings(deps, adapter);
          },
          reasoner: (request) async {
            captured.add(request);
            final kind = (request['payload'] as Map)['request_kind'];
            if (kind != 'main') {
              if (scenario == 'stop') {
                auxiliaryEntered.complete();
                return heldReply.future;
              }
              return {
                'content': scenario == 'malformed'
                    ? 'not JSON'
                    : jsonEncode(
                        scenario == 'ui'
                            ? {'elements': [], 'issues': []}
                            : {
                                'text': 'controlled-parser-output',
                                'tables': [],
                                'charts': [],
                              },
                      ),
                'complete': true,
                'tool_calls': [],
                'usage': {
                  'input_tokens': 1,
                  'output_tokens': 1,
                  'cached_input_tokens': 0,
                },
              };
            }
            return {
              'content': captured.length == 1 ? '' : 'Controlled complete.',
              'complete': captured.length > 1,
              'tool_calls': [
                if (captured.length == 1)
                  {
                    'id': 'native-own-source-1',
                    'name': scenario == 'ui' ? 'ui_annotate' : 'ocr_extract',
                    'arguments_json': jsonEncode({'path': sourcePath}),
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
        h = hCreated;
        final chat = await h.createChat();
        int? projectId;
        if (projectSource) {
          await h.db.customStatement(
            "INSERT OR IGNORE INTO app_data_migrations(migration_key,status) VALUES('workspace_project_files_v1','completed')",
          );
          final project = await ProjectRepository(
            h.db,
            workspaceStorage: () async => h.files.storage,
          ).createProject(name: 'Controlled source project');
          projectId = project.id;
          await ConversationRepositoryImpl(h.db).updateProject(chat, projectId);
        }
        final bytes = await File('assets/icons/logo.png').readAsBytes();
        await h.files.writeBytes(
          WorkspaceScopeBinding(conversationId: chat, projectId: projectId),
          WorkspacePath.parse(sourcePath),
          bytes,
          mimeType: 'image/png',
          actor: WorkspaceActor.user,
        );
        if (scenario != 'consent_denied') {
          expect(await consent.approve(consent.beginReview(ownScope)), true);
        }
        operation = consent.beginOperation();
        final completion = h.facade
            .watchTurn(chat)
            .firstWhere(
              (state) => !state.active && state.lastStopReason != null,
            );
        try {
          await h.facade.send(
            RuntimeSendRequest(
              conversationId: chat,
              isNewConversation: false,
              text: 'Controlled native source processing.',
              identity: h.db.localDataIdentity,
              transferOperation: operation,
              model: EvaluationTask.fromJson({
                'version': 1,
                'id': 'own-ocr',
                'question': 'Controlled source.',
                'model_profile': {'supports_vision': true},
              }).model,
            ),
          );
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (h.facade.isTurnInProgress(chat)) {
            if (scenario == 'stop' && auxiliaryEntered.isCompleted) {
              await h.facade.stop(chat).timeout(const Duration(seconds: 2));
              break;
            }
            final session = await h.sessions.getChatSession(chat);
            final runId = session?.activeTurnRunId;
            final pause = runId == null ? null : await h.runs.pauses.get(runId);
            if (pause != null) {
              final category = agentPermissionCategoryFromJson(
                pause.permissionCategory,
              )!;
              if (scenario == 'permission_denied' &&
                  category == AgentPermissionCategory.projectVaultRead) {
                sourceAuthorityIntervened = true;
                await h.permissions.denyForRun(
                  runId: runId!,
                  category: category,
                  scope: pause.permissionScope,
                );
              } else {
                if (scenario == 'revision_changed' &&
                    category == AgentPermissionCategory.projectVaultRead) {
                  sourceAuthorityIntervened = true;
                  await h.files.writeBytes(
                    WorkspaceScopeBinding(
                      conversationId: chat,
                      projectId: projectId,
                    ),
                    WorkspacePath.parse(sourcePath),
                    Uint8List.fromList([...bytes, 0]),
                    mimeType: 'image/png',
                    actor: WorkspaceActor.user,
                  );
                }
                await h.permissions.allowOnceForRun(
                  runId: runId!,
                  category: category,
                  scope: pause.permissionScope,
                );
              }
            }
            if (DateTime.now().isAfter(deadline)) {
              throw StateError('native_ocr_control_deadline');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          final terminal = await completion.timeout(const Duration(seconds: 2));
          expect(
            terminal.lastStopReason,
            scenario == 'consent_denied'
                ? TurnStopReason.consentBlocked
                : scenario == 'stop'
                ? TurnStopReason.cancelled
                : TurnStopReason.completed,
          );
          final aux = captured
              .where((r) => (r['payload'] as Map)['request_kind'] != 'main')
              .toList();
          if (scenario == 'permission_denied' ||
              scenario == 'revision_changed') {
            expect(sourceAuthorityIntervened, true);
            expect(aux, isEmpty);
            expect(adapter.receipts, isEmpty);
            expect(captured, hasLength(2));
            final delivered =
                (captured.last['payload'] as Map)['messages'] as List;
            expect(
              delivered.whereType<Map>().any(
                (m) =>
                    m['role'] == 'tool' &&
                    m['tool_call_id'] == 'native-own-source-1',
              ),
              true,
            );
          } else if (scenario == 'consent_denied') {
            expect(aux, isEmpty);
            expect(adapter.receipts, isEmpty);
            expect(captured, hasLength(1));
            final runs = await h.db.select(h.db.agentRuns).get();
            final steps = await h.runs.getSteps(runs.single.id);
            expect(
              steps.any(
                (step) =>
                    step.capability ==
                        (projectSource
                            ? 'agent_project_extract_ocr'
                            : 'agent_workspace_extract_ocr') &&
                    step.status.toString().contains('failed'),
              ),
              true,
            );
          } else {
            expect(aux, hasLength(1));
            expect(
              adapter.receipts.single['source_image_sha256'],
              sha256.convert(bytes).toString(),
            );
            expect(adapter.receipts.single['native_max_tokens'], isNull);
            final wireImages = _images(
              (aux.single['payload'] as Map)['messages'],
            );
            expect(wireImages, hasLength(1));
            expect(
              sha256.convert(base64Decode(wireImages.single.split(',').last)),
              sha256.convert(bytes),
            );
            expect(
              auxiliaryZone!.run(
                () => evaluationAuxiliaryPhaseIsCurrent(
                  scenario == 'ui' ? 'aux_ui' : 'aux_ocr',
                ),
              ),
              false,
            );
            expect((aux.single['payload'] as Map)['tools'], isEmpty);
            expect(
              captured.map((r) => r['sequence']),
              scenario == 'stop' ? [1, 2] : [1, 2, 3],
            );
            final messages =
                (captured.last['payload'] as Map)['messages'] as List;
            if (scenario != 'stop') {
              expect(
                messages.whereType<Map>().any(
                  (m) =>
                      m['role'] == 'tool' &&
                      m['tool_call_id'] == 'native-own-source-1',
                ),
                true,
              );
              expect(
                jsonEncode(messages),
                contains(
                  scenario == 'malformed'
                      ? 'invalid structured output'
                      : scenario == 'ui'
                      ? 'elements'
                      : 'controlled-parser-output',
                ),
              );
            }
          }
          if (scenario != 'stop') {
            expect(nativeKinds.last, 'main');
          } else {
            heldReply.complete({
              'content': jsonEncode({
                'text': 'late discarded',
                'tables': [],
                'charts': [],
              }),
              'complete': true,
              'tool_calls': [],
            });
            await Future<void>.delayed(const Duration(milliseconds: 10));
            expect(captured, hasLength(2));
          }
        } finally {
          if (!heldReply.isCompleted) {
            heldReply.complete({
              'content': '',
              'complete': true,
              'tool_calls': [],
            });
          }
          await h.facade.stop(chat);
          await h.close();
          consent.close();
        }
      },
    );
  }
}
