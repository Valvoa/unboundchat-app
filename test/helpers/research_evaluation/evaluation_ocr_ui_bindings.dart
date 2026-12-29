// SPDX-License-Identifier: MIT
// Explicit provider emulation; the native engine/parser/capabilities are intact.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_capabilities.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_scope.dart';
import 'evaluation_context_compressor.dart';
import 'evaluation_reasoner.dart';
import 'evaluation_tool_binding_turn.dart';
import 'research_evaluation_harness.dart';

/// Every inherited HTTP method refuses independently of the stream override.
class EvaluationOcrHttpRefusal implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => throw StateError('evaluation_ocr_provider_http_forbidden');
  @override
  void close({bool force = false}) {}
}

const evaluationOcrPlaceholderApiKey = 'fake-evaluation-ocr-key-never-sent';

/// Own-token transport for unchanged native OCR prompts and JSON decoding.
/// No recipient-retention guarantee is asserted; native ZDR refusals remain.
class EvaluationOcrOwnTransport extends OpenRouterService {
  EvaluationOcrOwnTransport({
    required this.model,
    required AiTransferClientAdmission admission,
    required this.ownScope,
  }) : super(
         apiKey: evaluationOcrPlaceholderApiKey,
         dio: Dio()..httpClientAdapter = EvaluationOcrHttpRefusal(),
         consentAdmission: admission,
       ) {
    if (ownScope.purpose != AiTransferPurpose.ocr ||
        !ownScope.data.containsAll({
          AiTransferData.text,
          AiTransferData.instructions,
          AiTransferData.image,
        }) ||
        ownScope.recipients.isEmpty) {
      throw ArgumentError('evaluation_ocr_own_scope');
    }
  }
  final EvaluationModelService Function() model;
  final AiTransferConsentScope ownScope;
  final receipts = <Map<String, Object?>>[];

  @override
  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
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
    CancelToken? cancelToken,
  }) async* {
    void requireCurrent() {
      final phase = evaluationModelRequestKind;
      if (!{'aux_ocr', 'aux_ui'}.contains(phase) ||
          !evaluationAuxiliaryPhaseIsCurrent(phase) ||
          transferPurpose != AiTransferPurpose.ocr ||
          transferOperation == null ||
          !consentAdmission!.service.isOperationCurrent(transferOperation) ||
          requestIsCurrent?.call() != true ||
          zdrEnabled ||
          webSearchEnabled ||
          supportsImageGeneration ||
          (tools?.isNotEmpty ?? false) ||
          serverTools != null) {
        throw StateError('evaluation_ocr_own_transport_authority');
      }
    }

    requireCurrent();
    final encoded = [for (final message in messages) message.toJson()];
    final categories = {
      ...aiTransferPayloadCategories({
        'messages': encoded,
      }, AiTransferPurpose.ocr),
      for (final message in messages) ...message.sourceData,
    };
    if (!ownScope.data.containsAll(categories)) {
      throw StateError('evaluation_ocr_own_disclosure_categories');
    }
    // Reproduce actual final consent admission for the declared own recipient,
    // not the OpenRouter routing contract that this emulator never contacts.
    await consentAdmission!.requireCurrent();
    final permit = await consentAdmission!.admit(ownScope);
    requireCurrent();
    final images = <String>[];
    void visit(Object? value) {
      if (value is Map) {
        if (value['type'] == 'image_url') {
          final url = (value['image_url'] as Map?)?['url'];
          if (url is String) images.add(url);
        }
        for (final child in value.values) {
          visit(child);
        }
      } else if (value is List) {
        for (final child in value) {
          visit(child);
        }
      }
    }

    visit(encoded);
    if (images.length != 1 ||
        !RegExp(
          r'^data:image/(png|jpeg|webp);base64,',
        ).hasMatch(images.single)) {
      throw StateError('evaluation_ocr_own_image_format_unqualified');
    }
    final imageBytes = base64Decode(images.single.split(',').last);
    if (imageBytes.isEmpty || imageBytes.length > 10 * 1024 * 1024) {
      throw StateError('evaluation_ocr_own_image_bound');
    }
    if (!evaluationAuxiliarySourceMatches(transferOperation, imageBytes)) {
      throw StateError('evaluation_ocr_native_source_mismatch');
    }
    receipts.add({
      'request_kind': evaluationModelRequestKind,
      'provider_boundary': 'own_token_provider_emulated_native_ocr_engine',
      'source_image_bytes': imageBytes.length,
      'source_image_sha256': sha256.convert(imageBytes).toString(),
      'native_max_tokens': maxTokens,
      'own_destination': ownScope.destination,
    });
    final nativeTurn = evaluationToolBindingTurn!;
    final ownedCancel = cancelToken ?? CancelToken();
    var active = true;
    nativeTurn.scope.token.cancelled.then<void>((_) {
      if (active && !ownedCancel.isCancelled) {
        ownedCancel.cancel('evaluation_native_auxiliary_cancelled');
      }
    }).ignore();
    try {
      await for (final chunk in model().streamMessage(
        modelId: modelId,
        messages: messages,
        tools: const [],
        maxTokens: maxTokens,
        transferPurpose: transferPurpose,
        transferOperation: transferOperation,
        requestIsCurrent: requestIsCurrent,
        cancelToken: ownedCancel,
      )) {
        requireCurrent();
        if (!consentAdmission!.service.isPermitCurrent(permit)) {
          throw StateError('evaluation_ocr_own_consent_revoked');
        }
        yield chunk;
      }
    } finally {
      active = false;
    }
  }
}

class _NativeAuxiliaryExecutor
    implements AgentCapabilityExecutor, AgentOcrEgressPreparation {
  const _NativeAuxiliaryExecutor(this.native, this.preparation, this.kind);
  final AgentCapabilityExecutor native;
  final AgentOcrEgressPreparation preparation;
  final String kind;
  @override
  AgentCapabilityDefinition get definition => native.definition;
  @override
  AgentPermissionCategory get readPermissionCategory =>
      preparation.readPermissionCategory;
  @override
  Future<(String, List<int>)?> prepareEgress(AgentCapabilityCall call) =>
      preparation.prepareEgress(call);
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) =>
      evaluationNativeAuxiliaryInvocation(
        call: call,
        kind: kind,
        invoke: () => native.execute(call),
      );
}

/// Genuine workspace/project branches; own PDF/GIF transport remains unqualified.
List<AgentCapabilityExecutor> evaluationOcrUiBindings(
  ResearchEvaluationDependencies dependencies,
  EvaluationOcrOwnTransport service,
) {
  final engine = OpenRouterAgentOcrEngine(service);
  final ocr = AgentWorkspaceExtractOcrCapability(dependencies.runFiles, engine);
  final ui = AgentWorkspaceAnnotateUiScreenshotCapability(
    dependencies.runFiles,
    engine,
  );
  final projects = ProjectRepository(dependencies.db);
  final projectOcr = AgentProjectExtractOcrCapability(
    projects,
    engine,
    workspaceFiles: () async => dependencies.files,
    contexts: dependencies.contexts,
  );
  final projectUi = AgentProjectAnnotateUiScreenshotCapability(
    projects,
    engine,
    workspaceFiles: () async => dependencies.files,
    contexts: dependencies.contexts,
  );
  return [
    _NativeAuxiliaryExecutor(projectOcr, projectOcr, 'aux_ocr'),
    _NativeAuxiliaryExecutor(projectUi, projectUi, 'aux_ui'),
    _NativeAuxiliaryExecutor(ocr, ocr, 'aux_ocr'),
    _NativeAuxiliaryExecutor(ui, ui, 'aux_ui'),
  ];
}
