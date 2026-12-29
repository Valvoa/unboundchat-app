// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

void _requireMediaPrivacy(
  AgentCapabilityCall call,
  OpenRouterService service, {
  required bool supportsZdr,
}) {
  call.throwIfCancelled();
  call.requireRequestCurrent?.call();
  if (call.zdrEnabled && (!supportsZdr || service.isFreeTier)) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.retentionUnavailable,
    );
  }
}

AiTransferConsentOperation? _mediaTransferOperation(
  OpenRouterService service,
  AgentCapabilityCall call,
) {
  final admission = service.consentAdmission;
  if (admission == null) return null;
  final operation = call.transferOperation;
  if (operation is! AiTransferConsentOperation ||
      !admission.service.isOperationCurrent(operation)) {
    return null;
  }
  return operation;
}

/// Explains an image-model failure so the agent neither retries a request
/// that cannot succeed nor reports a bare "service error".
///
/// A request the provider accepted may already have been billed, so only
/// transient provider states invite one more attempt.
AgentCapabilityResult _imageProviderFailure(OpenRouterException error) {
  final (reason, retryable) = switch (error.code) {
    ApiErrorCode.responseTooLarge => (
      'The image model returned an image larger than this app can receive.',
      false,
    ),
    ApiErrorCode.contentPolicy => (
      'The image model refused this prompt under its content policy.',
      false,
    ),
    ApiErrorCode.paymentRequired => (
      'The OpenRouter account has too few credits for this image model.',
      false,
    ),
    ApiErrorCode.authError => ('The OpenRouter API key was rejected.', false),
    ApiErrorCode.modelNotFound => (
      'The configured image model is not available.',
      false,
    ),
    ApiErrorCode.invalidRequest => (
      'The image model rejected the request.',
      false,
    ),
    ApiErrorCode.rateLimit || ApiErrorCode.freeTierBusy => (
      'The image model is rate limited right now.',
      true,
    ),
    ApiErrorCode.serviceUnavailable ||
    ApiErrorCode.timeout ||
    ApiErrorCode.networkError ||
    'stream_error' => (
      'The connection to the image model failed before an image arrived.',
      true,
    ),
    _ => ('The image model failed before returning an image.', false),
  };
  return AgentCapabilityResult(
    data: {
      'error': 'image_provider_failed',
      'error_code': error.errorCode,
      'retryable': retryable,
      'hint': retryable
          ? 'Retry once at most; the failed attempt may already be billed.'
          : 'Do not retry. Tell the user no image was created and why.',
    },
    error: reason,
  );
}

/// Generates an image with an image-output model and saves it to the workspace.
class AgentGenerateImageCapability extends WorkspaceCapability {
  const AgentGenerateImageCapability(
    super.workspaceRepository,
    this._service,
    this._costRecorder,
    this._models, {
    FutureOr<OpenRouterService?> Function()? serviceResolver,
    List<UnifiedModel> Function()? modelsResolver,
  }) : _serviceResolver = serviceResolver,
       _modelsResolver = modelsResolver;

  final OpenRouterService? _service;
  final GenerationCostRecorder _costRecorder;
  final List<UnifiedModel> _models;
  final FutureOr<OpenRouterService?> Function()? _serviceResolver;
  final List<UnifiedModel> Function()? _modelsResolver;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_generate_image',
    description:
        'Create an image from a prompt and save it in the workspace. Example: prompt="A blue mountain at sunrise", aspect_ratio="16:9". The selected model is used when it supports image output; otherwise a configured image model is used.',
    egress: [
      AgentEgressField(argument: 'prompt', kind: AgentEgressKind.requestBody),
      AgentEgressField(
        argument: 'aspect_ratio',
        kind: AgentEgressKind.requestBody,
      ),
    ],
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['prompt'],
      'properties': {
        'prompt': {
          'type': 'string',
          'minLength': 1,
          'maxLength': 2000,
          'description': 'Image description sent to the image model.',
        },
        'aspect_ratio': {
          'type': 'string',
          'enum': ['1:1', '16:9', '9:16', '4:3', '3:4'],
          'description': 'Desired width to height ratio; default 1:1.',
        },
        'file_name': {
          'type': 'string',
          'maxLength': 120,
          'description': 'Optional plain PNG or JPEG file name.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final prompt = call.arguments['prompt']?.toString().trim() ?? '';
    if (prompt.isEmpty || prompt.length > 2000) {
      return AgentCapabilityResult.failure(
        'Provide a prompt up to 2000 characters.',
      );
    }
    final ratio = call.arguments['aspect_ratio']?.toString() ?? '1:1';
    if (!{'1:1', '16:9', '9:16', '4:3', '3:4'}.contains(ratio)) {
      return AgentCapabilityResult.failure('Invalid aspect_ratio.');
    }
    final model = (_modelsResolver?.call() ?? _models)
        .where(
          (item) =>
              item.provider == ApiProviderType.openRouter &&
              item.supportsImageGeneration,
        )
        .toList();
    final service = model.isEmpty
        ? null
        : _serviceResolver == null
        ? _service
        : await _serviceResolver();
    if (service == null || model.isEmpty) {
      return const AgentCapabilityResult(
        data: {'error': 'no_image_model'},
        error: 'No image-output model is configured.',
      );
    }
    final selected =
        model.where((item) => item.id == call.modelId).firstOrNull ??
        model.where((item) => item.id.contains('flash-image')).firstOrNull ??
        model.first;
    _requireMediaPrivacy(call, service, supportsZdr: selected.supportsZdr);
    final requestedName = call.arguments['file_name']?.toString();
    final safeName = requestedName == null
        ? 'generated-image.png'
        : safeOperationFileNameArgument(requestedName);
    if (safeName == null ||
        !(safeName.toLowerCase().endsWith('.png') ||
            safeName.toLowerCase().endsWith('.jpg') ||
            safeName.toLowerCase().endsWith('.jpeg'))) {
      return AgentCapabilityResult.failure(
        'file_name must be a plain PNG or JPEG name.',
      );
    }
    final operation = _mediaTransferOperation(service, call);
    if (service.consentAdmission != null && operation == null) {
      return AgentCapabilityResult.failure(
        'Image transfer consent is unavailable.',
      );
    }
    final urls = <String>[];
    try {
      await _costRecorder.runPaid<void>(
        modelId: selected.id,
        service: service,
        free: service.isFreeTier,
        parent: call.budgetParent,
        request: (attempt) async {
          attempt.checkBeforeDispatch(() {
            _requireMediaPrivacy(
              call,
              service,
              supportsZdr: selected.supportsZdr,
            );
          });
          await for (final chunk in service.streamMessage(
            transferPurpose: AiTransferPurpose.agent,
            transferOperation: operation,
            modelId: selected.id,
            messages: [
              ChatMessage(
                role: 'user',
                content: 'Create one image with aspect ratio $ratio. $prompt',
              ),
            ],
            supportsImageGeneration: true,
            zdrEnabled: call.zdrEnabled,
            requestIsCurrent: call.requestIsCurrent,
          )) {
            attempt.capture(chunk.generationId, chunk.usage);
            if (chunk.imageUrls != null) urls.addAll(chunk.imageUrls!);
          }
        },
      );
      // log-hygiene: ignore OpenRouterService logs the stream failure; the typed result goes to the model.
    } on OpenRouterException catch (error) {
      call.throwIfCancelled();
      return _imageProviderFailure(error);
    }
    call.throwIfCancelled();
    final dataUrl = urls
        .where((url) => url.startsWith('data:image/'))
        .firstOrNull;
    if (dataUrl == null) {
      return AgentCapabilityResult.failure(
        'The image model did not return embedded image data.',
      );
    }
    final match = RegExp(
      r'^data:image/(png|jpeg|webp);base64,(.+)$',
      dotAll: true,
    ).firstMatch(dataUrl);
    if (match == null || match.group(2)!.length > 16000000) {
      return AgentCapabilityResult.failure(
        'Image data is unsupported or too large.',
      );
    }
    final bytes = base64Decode(match.group(2)!);
    final decoder = image.findDecoderForData(bytes);
    final info = decoder?.startDecode(bytes);
    if (info == null || info.width * info.height > 40000000) {
      return AgentCapabilityResult.failure('Image data could not be decoded.');
    }
    final decoded = match.group(1) == 'webp' ? decoder!.decodeFrame(0) : null;
    if (match.group(1) == 'webp' && decoded == null) {
      return AgentCapabilityResult.failure('Image data could not be decoded.');
    }
    final encoded = decoded == null ? bytes : image.encodePng(decoded);
    if (encoded.length > maxProjectImageBytesForAgent) {
      return AgentCapabilityResult.failure('Generated image is too large.');
    }
    final mime = match.group(1) == 'jpeg' ? 'image/jpeg' : 'image/png';
    final name = mime == 'image/jpeg'
        ? safeName.replaceFirst(RegExp(r'\.png$', caseSensitive: false), '.jpg')
        : safeName.replaceFirst(
            RegExp(r'\.(jpg|jpeg)$', caseSensitive: false),
            '.png',
          );
    final file = await workspaceRepository.createBinaryArtifact(
      run: call.run,
      fileName: name,
      bytes: encoded,
      mimeType: mime,
    );
    return AgentCapabilityResult.ok(
      {
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'width': info.width,
        'height': info.height,
        'mime_type': mime,
      },
      imageAttachments: [
        AgentCapabilityImageAttachment(
          base64Data: base64Encode(encoded),
          mimeType: mime,
          fileName: file.fileName,
        ),
      ],
    );
  }
}

/// Turns text into a spoken audio artifact in the workspace.
class AgentTextToSpeechCapability extends WorkspaceCapability {
  const AgentTextToSpeechCapability(
    super.workspaceRepository,
    this._service,
    this._costRecorder,
    this._audioModelKey, {
    FutureOr<OpenRouterService?> Function()? serviceResolver,
    String? Function()? audioModelKeyResolver,
    List<UnifiedModel> Function()? modelsResolver,
  }) : _serviceResolver = serviceResolver,
       _audioModelKeyResolver = audioModelKeyResolver,
       _modelsResolver = modelsResolver;
  final OpenRouterService? _service;
  final GenerationCostRecorder _costRecorder;
  final String? _audioModelKey;
  final FutureOr<OpenRouterService?> Function()? _serviceResolver;
  final String? Function()? _audioModelKeyResolver;
  final List<UnifiedModel> Function()? _modelsResolver;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_text_to_speech',
    description:
        'Turn up to 4000 characters into a WAV audio workspace artifact using the configured cloud speech model. Example: text="Welcome to the show.", voice="alloy".',
    egress: [
      AgentEgressField(argument: 'text', kind: AgentEgressKind.requestBody),
      AgentEgressField(argument: 'voice', kind: AgentEgressKind.requestBody),
    ],
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['text'],
      'properties': {
        'text': {
          'type': 'string',
          'minLength': 1,
          'maxLength': 4000,
          'description': 'Words to speak; sent to the speech model.',
        },
        'voice': {
          'type': 'string',
          'maxLength': 32,
          'description': 'Optional supported voice name; default alloy.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final service = _serviceResolver == null
        ? _service
        : await _serviceResolver();
    final text = call.arguments['text']?.toString() ?? '';
    if (text.isEmpty || text.length > 4000) {
      return AgentCapabilityResult.failure(
        'Provide text up to 4000 characters.',
      );
    }
    final requestedVoice = call.arguments['voice']?.toString() ?? '';
    final voice = requestedVoice.isEmpty ? 'alloy' : requestedVoice;
    if (!RegExp(r'^[a-z][a-z0-9_-]{0,31}$').hasMatch(voice)) {
      return AgentCapabilityResult.failure('Invalid voice name.');
    }
    final parts =
        (_audioModelKeyResolver == null
                ? _audioModelKey
                : _audioModelKeyResolver())
            ?.split(':');
    if (service == null ||
        parts == null ||
        parts.length < 2 ||
        parts.first != 'openRouter') {
      return AgentCapabilityResult.failure(
        'No cloud speech model is configured.',
      );
    }
    final modelId = parts.skip(1).join(':');
    final model = _modelsResolver
        ?.call()
        .where(
          (item) =>
              item.provider == ApiProviderType.openRouter && item.id == modelId,
        )
        .firstOrNull;
    _requireMediaPrivacy(
      call,
      service,
      supportsZdr: model?.supportsZdr ?? false,
    );
    final operation = _mediaTransferOperation(service, call);
    if (service.consentAdmission != null && operation == null) {
      return AgentCapabilityResult.failure(
        'Speech transfer consent is unavailable.',
      );
    }
    final bytes = await _costRecorder.runPaid<List<int>?>(
      modelId: modelId,
      service: service,
      free: service.isFreeTier,
      parent: call.budgetParent,
      request: (attempt) {
        attempt.checkBeforeDispatch(() {
          _requireMediaPrivacy(
            call,
            service,
            supportsZdr: model?.supportsZdr ?? false,
          );
        });
        return service.generateSpeech(
          transferPurpose: AiTransferPurpose.speech,
          transferOperation: operation,
          text: text,
          modelId: modelId,
          voice: voice,
          zdrEnabled: call.zdrEnabled,
          requestIsCurrent: call.requestIsCurrent,
          onGeneration: attempt.capture,
        );
      },
    );
    call.throwIfCancelled();
    if (bytes == null || bytes.isEmpty) {
      return AgentCapabilityResult.failure('Speech model returned no audio.');
    }
    final file = await workspaceRepository.createBinaryArtifact(
      run: call.run,
      fileName: 'speech.wav',
      bytes: bytes,
      mimeType: 'audio/wav',
    );
    return AgentCapabilityResult.ok({
      'file_id': file.syncId ?? file.id.toString(),
      'file_name': file.fileName,
      'duration_seconds': bytes.length > 44
          ? (bytes.length - 44) / 48000
          : null,
    });
  }
}

/// Attaches a bounded workspace image to the next vision model turn.
class AgentViewWorkspaceImageCapability extends WorkspaceCapability {
  const AgentViewWorkspaceImageCapability(super.workspaceRepository);

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_workspace_view_image',
    description:
        'Attach one workspace image to the next vision-capable model turn. Use file_id or exact file_name and a short purpose such as "read the chart labels". Images over 10 MB are rejected.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'properties': {
        'file_id': {'type': 'string', 'description': 'Workspace image ID.'},
        'file_name': {
          'type': 'string',
          'description': 'Exact workspace image name.',
        },
        'purpose': {
          'type': 'string',
          'maxLength': 200,
          'description': 'What to inspect in the image.',
        },
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    if (!call.modelSupportsVision) {
      return AgentCapabilityResult.failure(
        'The selected agent model does not support image inputs.',
      );
    }
    final resolved = await resolveFile(call);
    final file = resolved.file;
    if (file == null) {
      return AgentCapabilityResult.failure(
        resolved.error ?? 'Workspace image not found.',
      );
    }
    final mime = file.mimeType?.toLowerCase();
    if (!supportedAgentImageMimeTypes.contains(mime)) {
      return AgentCapabilityResult.failure(
        'Workspace file is not a supported image.',
      );
    }
    if (file.fileSize > maxProjectImageBytesForAgent) {
      return AgentCapabilityResult.failure(
        'Workspace image is too large for agent vision.',
      );
    }
    final purpose = call.arguments['purpose']?.toString().trim() ?? '';
    if (purpose.length > 200) {
      return AgentCapabilityResult.failure('Purpose is too long.');
    }
    final bytes = await workspaceRepository.readStoredFileBytes(
      runId: call.run.id,
      fileId: file.id,
    );
    call.throwIfCancelled();
    if (bytes == null) {
      return AgentCapabilityResult.failure('Workspace image not found.');
    }
    if (bytes.length > maxProjectImageBytesForAgent) {
      return AgentCapabilityResult.failure(
        'Workspace image is too large for agent vision.',
      );
    }
    final raw = Uint8List.fromList(bytes);
    final decoder = image.findDecoderForData(raw);
    final info = decoder?.startDecode(raw);
    if (info == null || info.width * info.height > 40000000) {
      return AgentCapabilityResult.failure(
        'Workspace image dimensions are unsupported.',
      );
    }
    var attachmentBytes = bytes;
    var attachmentMime = mime!;
    if (info.width > 2048 || info.height > 2048) {
      final decoded = decoder!.decodeFrame(0);
      if (decoded == null) {
        return AgentCapabilityResult.failure(
          'Workspace image could not be resized.',
        );
      }
      final scale =
          2048 / (info.width > info.height ? info.width : info.height);
      final resized = image.copyResize(
        decoded,
        width: (info.width * scale).round(),
        height: (info.height * scale).round(),
      );
      attachmentBytes = image.encodePng(resized);
      attachmentMime = 'image/png';
      if (attachmentBytes.length > maxProjectImageBytesForAgent) {
        return AgentCapabilityResult.failure(
          'Resized workspace image is too large for agent vision.',
        );
      }
    }
    return AgentCapabilityResult.ok(
      {
        'file_id': file.syncId ?? file.id.toString(),
        'file_name': file.fileName,
        'mime_type': mime,
        'size_bytes': bytes.length,
        'attachment_size_bytes': attachmentBytes.length,
        'downscaled': info.width > 2048 || info.height > 2048,
        'image_attached': true,
        if (purpose.isNotEmpty) 'purpose_char_count': purpose.length,
      },
      imageAttachments: [
        AgentCapabilityImageAttachment(
          base64Data: base64Encode(attachmentBytes),
          mimeType: attachmentMime,
          fileName: file.fileName,
        ),
      ],
    );
  }
}
