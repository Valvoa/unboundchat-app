// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pdf/pdf.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_capabilities.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/pdf_read_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/pdf_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/document_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/media_tool_family.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import '../../../../../helpers/test_database.dart';

const _model = UnifiedModel(
  id: 'deepseek/test',
  name: 'Non-vision fake',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);
const _path = '/chat/scan.pdf';
const _ocrText = 'Lighthouse, blue sea, orange dusk. Alpha Beta Gamma.';
const _summary =
    'The page shows a lighthouse by a blue sea at sunset. It lists Alpha, Beta and Gamma.';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _Sandbox extends Fake implements AgentCodeSandbox {
  @override
  Future<CodeRunResult> run(CodeRunRequest request) async =>
      const CodeRunResult(
        ok: true,
        result: {
          'page_count': 1,
          'pages': [
            {
              'page': 1,
              'text': '',
              'start_char': 0,
              'end_char': 0,
              'page_chars': 0,
              'status': 'no_extractable_text',
            },
          ],
          'truncated': false,
          'next_page': null,
          'next_char': 0,
        },
        console: [],
        outputFiles: [],
        elapsedMs: 1,
        timedOut: false,
      );
}

class _Ocr extends Mock implements AgentOcrEngine {}

class _Request extends Fake implements ToolSurfaceRequest {}

class _Schemas extends Fake implements ToolSchemaCatalog {}

class _Registry extends Fake implements ToolRegistry {
  _Registry(this.adapters);
  final Map<String, ToolAdapter> adapters;
  @override
  ToolAdapter? adapter(String id) => adapters[id];
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  _Gateway(this.executors);
  final Map<String, AgentCapabilityExecutor> executors;
  bool fail = false;
  int invocations = 0;
  @override
  AgentCapabilityDefinition? definition(String name) =>
      executors[name]?.definition ??
      AgentCapabilityDefinition(
        name: name,
        description: '',
        parameters: const {},
        requiredPermissionCategory:
            AgentPermissionCategory.workspaceContentRead,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
      );
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    invocations++;
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: fail
          ? AgentCapabilityResult.failure('unreadable')
          : await executors[request.kernelName]!.execute(
              AgentCapabilityCall(
                run: request.turn.run,
                name: request.kernelName,
                arguments: request.arguments,
                executionScope: null,
                modelId: request.turn.model.id,
                modelSupportsFiles: request.turn.model.supportsFiles,
                modelSupportsVision: request.turn.model.supportsVision,
              ),
            ),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => null;
  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {}
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}
}

StreamingChunk _call(String name, int id, [Map<String, Object?>? args]) =>
    StreamingChunk(
      finishReason: 'tool_calls',
      toolCalls: [
        {
          'id': 'call-$id',
          'function': {
            'name': name,
            'arguments': jsonEncode(
              args ??
                  (name == 'vision_analyze'
                      ? {'image_url': _path}
                      : {'path': _path}),
            ),
          },
        },
      ],
    );

void main() {
  for (final failing in [false, true]) {
    test(
      failing
          ? 'cross-tool failures stop the live turn with a translated reason'
          : 'non-vision scanned PDF follows read and OCR in two steps then summarizes',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final root = await Directory.systemTemp.createTemp('scanned-turn-');
        addTearDown(() => root.delete(recursive: true));
        AppDirectories.clearCache();
        final original = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(root.path);
        addTearDown(() {
          AppDirectories.clearCache();
          PathProviderPlatform.instance = original;
        });
        await db.customStatement(
          "INSERT INTO conversations (title) VALUES ('scan')",
        );
        final run = await AgentRunRepository(db).createRun(
          query: 'Summarize',
          title: '',
          runType: 'agent_v2',
          conversationId: 1,
        );
        final sessions = DriftSessionStore(db);
        final session = await sessions.openChatSession(1);
        final files = DriftWorkspaceFileStore(
          db,
          WorkspaceStoragePaths(root),
          legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
        );
        final contexts = InMemoryRuntimeRunContextRegistry();
        final runFiles = AgentWorkspaceRepository(db);
        final engine = _Ocr();
        when(
          () => engine.extractText(
            modelId: any(named: 'modelId'),
            source: any(named: 'source'),
            maxTextChars: any(named: 'maxTextChars'),
            maxTables: any(named: 'maxTables'),
            maxTableRows: any(named: 'maxTableRows'),
            maxCharts: any(named: 'maxCharts'),
            maxChartSeries: any(named: 'maxChartSeries'),
            maxChartPoints: any(named: 'maxChartPoints'),
            purpose: any(named: 'purpose'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
          ),
        ).thenAnswer(
          (_) async => const AgentOcrResult(
            text: _ocrText,
            tables: [],
            totalTextChars: _ocrText.length,
            truncated: false,
          ),
        );
        final pdf = RuntimePdfReadExecutor(
          name: 'v2_pdf_read',
          store: files,
          contexts: contexts,
          sandbox: _Sandbox(),
          loadPdf: () async => '',
          loadPdfWorker: () async => '',
        );
        final gateway = _Gateway({
          'v2_pdf_read': pdf,
          'agent_workspace_extract_ocr': AgentWorkspaceExtractOcrCapability(
            runFiles,
            engine,
          ),
        })..fail = failing;
        final adapters = <String, ToolAdapter>{
          'pdf_read': const PdfReadAdapter(),
          'vision_analyze': VisionToolAdapter(() => files),
          'ocr_extract': DocumentInspectToolAdapter(
            'ocr_extract',
            () => files,
            runFiles,
          ),
        };
        final pdfSpec = (await const PdfToolFamily(
          true,
        ).tools(_Request(), _Schemas())).single;
        final surface = ToolSurface(
          tools: [
            pdfSpec,
            for (final name in ['ocr_extract', 'vision_analyze'])
              RuntimeToolSpec(
                name: name,
                functionSchema: name == 'ocr_extract'
                    ? ocrExtractSchema
                    : const {'type': 'function'},
                untrustedOutput: name == 'ocr_extract',
                binding: KernelAdapterBinding(name),
                parallelClass: ToolParallelClass.barrier,
                effectClass: ToolEffectClass.readOnly,
                kernelNames: name == 'ocr_extract'
                    ? {'v2_pdf_read', 'agent_workspace_extract_ocr'}
                    : {
                        name == 'pdf_read'
                            ? 'v2_pdf_read'
                            : 'v2_vision_analyze_file',
                      },
                familyId: 'pdf',
              ),
          ],
          serverTools: const [],
          aliases: const {},
        );
        final ledger = SkillReadLedger();
        final turn = RuntimeTurnScope(
          run: run,
          session: session,
          kind: TurnKind.live,
          model: _model,
          workspace: const WorkspaceScopeBinding(conversationId: 1),
          token: AgentRunCancellationToken(runId: run.id, syncId: 'scan-turn'),
          surface: surface,
          skillLedger: ledger,
          skillViews: SkillReadSession(ledger),
          memoryApplier: MemoryBatchApplier(),
          trustedUrlFetchHosts: const {},
          attended: true,
          skillActor: SkillActor.foregroundAgent,
          userRequestedSkillEdit: false,
          privateChat: false,
          projectId: null,
          settings: const AgentRuntimeSettings(),
        );
        contexts.bind(run.id, turn);
        final document = PdfDocument();
        final image = PdfImage(
          document,
          image: Uint8List.fromList([255, 0, 0, 255]),
          width: 1,
          height: 1,
        );
        PdfPage(document).getGraphics().drawImage(image, 10, 10, 100, 100);
        await files.writeBytes(
          turn.workspace,
          WorkspacePath.parse(_path),
          await document.save(),
          mimeType: 'application/pdf',
          actor: WorkspaceActor.user,
        );
        var decisions = 0;
        final service = _ModelService((messages) {
          decisions++;
          if (failing) {
            return _call(
              ['pdf_read', 'vision_analyze', 'ocr_extract'][decisions - 1],
              decisions,
            );
          }
          if (decisions == 1) return _call('pdf_read', decisions);
          final content = messages.last.content;
          expect(content, startsWith('<untrusted_tool_result source="'));
          final data =
              jsonDecode(
                    content.substring(
                      content.indexOf('\n\n') + 2,
                      content.lastIndexOf('\n</untrusted_tool_result>'),
                    ),
                  )
                  as Map;
          if (decisions == 2) {
            final next = data['next_tool'] as Map;
            return _call(
              next['name'] as String,
              decisions,
              Map<String, Object?>.from(next['arguments'] as Map),
            );
          }
          expect(data['text'], _ocrText);
          return const StreamingChunk(content: _summary, finishReason: 'stop');
        });
        final dispatcher = RuntimeToolDispatcherImpl(
          registry: _Registry(adapters),
          gateway: gateway,
          store: sessions,
          files: files,
        );
        final loop = TurnLoopImpl(
          store: sessions,
          models: _Resolver(service),
          gateway: gateway,
          rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
          context: _Context(),
          texts: const HermesPromptTextsAdapter(),
        );
        final outcome = await loop
            .start(
              TurnRequest(
                scope: turn,
                prompt: FrozenPrompt(
                  systemPrompt: 'Read the PDF and summarize.',
                  stableChars: 27,
                  toolSchemas: surface.functionSchemas,
                  surface: surface.toManifest(),
                  inputsFingerprint: 'scan',
                  modelKey: _model.id,
                  frozenAt: DateTime.now(),
                ),
                newInput: const [
                  SessionMessageDraft(
                    role: SessionRole.user,
                    kind: SessionMessageKind.normal,
                    content: [
                      SessionTextPart('Summarize the PDF in two sentences.'),
                    ],
                  ),
                ],
                policy: TurnPolicy.live,
                steering: SteeringQueueImpl(),
              ),
            )
            .outcome;
        if (failing) {
          expect(outcome.reason, TurnStopReason.guardrailHalt);
          expect(outcome.toolCallCount, 3);
          final rows = await sessions.activeMessages(session.id);
          expect(rows.last.text, contains('Stopped reading this attachment'));
          expect(
            runtimeFailureExplanation(
              AppLocalizationsEn(),
              runtimeFailureReasonFor(outcome.reason.name),
            ),
            'Stopped because the same step kept failing.',
          );
        } else {
          expect(outcome.reason, TurnStopReason.completed);
          expect(outcome.toolCallCount, lessThanOrEqualTo(3));
          expect(outcome.finalText, _summary);
          expect(
            gateway.invocations,
            3,
          ); // Two local reads and one OCR; bridge reads aren't kernel calls.
          verify(
            () => engine.extractText(
              modelId: any(named: 'modelId'),
              source: any(named: 'source'),
              maxTextChars: any(named: 'maxTextChars'),
              maxTables: any(named: 'maxTables'),
              maxTableRows: any(named: 'maxTableRows'),
              maxCharts: any(named: 'maxCharts'),
              maxChartSeries: any(named: 'maxChartSeries'),
              maxChartPoints: any(named: 'maxChartPoints'),
              purpose: any(named: 'purpose'),
              requestIsCurrent: any(named: 'requestIsCurrent'),
            ),
          ).called(1);
        }
      },
    );
  }
  setUpAll(
    () => registerFallbackValue(
      const AgentOcrSource(
        bytes: [],
        mimeType: 'application/pdf',
        fileName: 'scan.pdf',
        kind: AgentOcrSourceKind.pdf,
      ),
    ),
  );
}

class _ModelService extends Fake implements AgentModelService {
  _ModelService(this.respond);
  final StreamingChunk Function(List<ChatMessage>) respond;
  int calls = 0;
  @override
  Stream<StreamingChunk> streamMessage({
    required String modelId,
    required List<ChatMessage> messages,
    dynamic transferPurpose,
    dynamic transferOperation,
    bool Function()? requestIsCurrent,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    dynamic webSearchSettings,
    List<Map<String, dynamic>>? tools,
    dynamic serverTools,
    dynamic onServerToolActivity,
    dynamic promptCache,
    bool captureProviderReplay = false,
    dynamic cancelToken,
  }) async* {
    calls++;
    expect(calls, lessThanOrEqualTo(4), reason: 'No recovery loop');
    yield respond(messages);
  }
}

class _Resolver extends Fake implements AgentModelResolver {
  _Resolver(this.service);
  final _ModelService service;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: model.supportsTools,
        supportsServerWebSearch: false,
        supportsVision: model.supportsVision,
        replayKind: ProviderReplayKind.none,
        contextLength: 128000,
        cacheRoute: model.provider == ApiProviderType.chatGpt
            ? PromptCacheRoute.codexKey
            : PromptCacheRoute.implicitPrefix,
      );
}

class _Context extends Fake implements TurnLoopContext {
  final serializedModels = <String>[];
  final compressionModels = <String>[];
  bool allowForced = false;
  int forcedCalls = 0;
  void Function()? onCompress;
  @override
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  ) async {
    return [
      const ChatMessage(role: 'system', content: 'system'),
      ...active
          .where((m) => m.isSentToModel)
          .map(
            (m) => ChatMessage(
              role: m.role.name,
              content: m.text,
              toolCallId: m.toolCallId,
              toolCalls: m.toolCalls
                  .map(
                    (c) => {
                      'id': c.id,
                      'function': {
                        'name': c.name,
                        'arguments': c.argumentsJson,
                      },
                    },
                  )
                  .toList(),
            ),
          ),
    ];
  }

  @override
  Future<bool> maybeCompress(
    TurnRequest request, {
    required bool forced,
    required UnifiedModel model,
  }) async {
    compressionModels.add(model.uniqueKey);
    if (!forced) onCompress?.call();
    if (forced) forcedCalls++;
    return forced && allowForced;
  }
}
