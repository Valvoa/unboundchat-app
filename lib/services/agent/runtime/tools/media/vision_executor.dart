// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../../../../core/utils/sensitive_data_redactor.dart';
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../../../tools/public_url_fetch_transport.dart';
import '../../../../tools/public_image_loader.dart';
import '../../contracts/run_context_registry.dart';
import 'vision_url_read_operation.dart';
import '../../../trace/agent_fault_classifier.dart';

// The kernel logs the returned structured cause at the capability boundary.
AgentCapabilityResult _visionFailure(String code, String message) {
  final fault = AgentFaultClassifier.result(
    {'error_type': code},
    error: message,
    origin: 'vision.admission',
  )!;
  return AgentCapabilityResult(
    data: {'error_type': code},
    error: message,
    faultCode: fault.code,
    faultStage: fault.stage.name,
    errorCause: fault.message,
    errorOrigin: fault.origin,
  );
}

/// Reads one app workspace image for the next vision model call.
class RuntimeVisionFileExecutor implements AgentCapabilityExecutor {
  RuntimeVisionFileExecutor({
    required this.contexts,
    required this.files,
    this.project = false,
  });

  final RuntimeRunContextRegistry contexts;
  final WorkspaceFileStore Function() files;
  final bool project;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: project ? 'v2_project_vision_analyze_file' : 'v2_vision_analyze_file',
    description: 'Attach an app workspace image to the model.',
    requiredPermissionCategory: project
        ? AgentPermissionCategory.projectVaultRead
        : AgentPermissionCategory.workspaceContentRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: const {
      'type': 'object',
      'required': ['path'],
      'properties': {
        'path': {'type': 'string'},
        'question': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final turn = contexts.lookup(call.run.id);
    if (turn == null) {
      return _visionFailure(
        'runtime_context_missing',
        'Runtime context missing.',
      );
    }
    final raw = call.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    if (path == null ||
        (path.mount == WorkspaceMount.project) != project ||
        path.mount == WorkspaceMount.home) {
      return _visionFailure('invalid_arguments', 'Invalid image path.');
    }
    final entry = await files().stat(turn.workspace, path);
    if (entry == null || entry.kind != WorkspaceEntryKind.file) {
      return _visionFailure('not_found', 'Image missing.');
    }
    if (entry.sizeBytes > 10 * 1024 * 1024) {
      return _visionFailure('too_large', 'Image is too large.');
    }
    final mime = entry.mimeType;
    if (!{
      'image/png',
      'image/jpeg',
      'image/webp',
      'image/gif',
    }.contains(mime)) {
      return _visionFailure('unsupported_format', 'Unsupported image format.');
    }
    final bytes = await files().readBytes(
      turn.workspace,
      path,
      maxBytes: 10 * 1024 * 1024,
    );
    return AgentCapabilityResult.ok(
      {'path': path.display, 'question': call.arguments['question']},
      imageAttachments: [
        AgentCapabilityImageAttachment(
          base64Data: base64Encode(bytes),
          mimeType: mime!,
          fileName: path.name,
        ),
      ],
    );
  }
}

/// Fetches one public image through the pinned public-host transport.
class RuntimeVisionUrlExecutor implements AgentCapabilityExecutor {
  RuntimeVisionUrlExecutor(
    this.contexts, {
    PublicUrlFetchTransport? transport,
    this.timeout = const Duration(seconds: 30),
  }) : _transport = transport ?? PublicUrlFetchTransport();

  final RuntimeRunContextRegistry contexts;
  final PublicUrlFetchTransport _transport;
  final Duration timeout;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_vision_analyze_url',
    description: 'Attach one public image URL to the model.',
    requiredPermissionCategory: AgentPermissionCategory.urlFetch,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    egress: [AgentEgressField(argument: 'url', kind: AgentEgressKind.url)],
    parameters: {
      'type': 'object',
      'required': ['url'],
      'properties': {
        'url': {'type': 'string'},
        'question': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final turn = contexts.lookup(call.run.id);
    if (turn == null) {
      return _visionFailure(
        'runtime_context_missing',
        'Runtime context missing.',
      );
    }
    final raw = call.arguments['url'];
    final uri = raw is String ? Uri.tryParse(raw) : null;
    if (uri == null ||
        !{'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return _visionFailure('invalid_arguments', 'Invalid public image URL.');
    }
    final redacted = SensitiveDataRedactor.redact(raw);
    if (redacted.contains('[REDACTED]') ||
        redacted.contains('[VENDOR_KEY_REDACTED]') ||
        redacted.contains('[JWT_REDACTED]')) {
      return _visionFailure(
        'permission_denied',
        'Image URL may contain a secret.',
      );
    }
    final operation = VisionUrlReadOperation(
      timeout: timeout > const Duration(seconds: 30)
          ? const Duration(seconds: 30)
          : timeout,
      check: () {
        call.throwIfCancelled();
        call.requireRequestCurrent?.call();
        if (!identical(contexts.lookup(call.run.id), turn) ||
            !turn.token.requestIsCurrent) {
          throw const AgentCapabilityCancelledException();
        }
      },
      cancellationSignals: [turn.token.cancelled, ?call.cancellationSignal],
    );
    final cancellation = PublicImageLoadCancellation();
    unawaited(
      operation.cancellationSignal.then<void>((_) => cancellation.cancel()),
    );
    Future<PublicImageData>? loading;
    AgentCapabilityResult failure(String code, {AgentFault? fault}) =>
        AgentCapabilityResult(
          data: {'error_type': code},
          error: code,
          faultCode: fault?.code,
          faultStage: fault?.stage.name,
          errorCause: fault?.message,
          errorOrigin: fault?.origin,
          policyDenied: fault?.policyDenied ?? false,
          unknownEffect: fault?.unknownEffect ?? false,
        );
    // Response facts belong to this load, never a shared executor field: URL
    // tools may run in parallel and must not borrow another request's status.
    final transport = _VisionUrlFetchTransport(_transport);
    final loader = PublicImageLoader(
      transport: transport,
      maxByteCount: 10 * 1024 * 1024,
      maxRedirects: 0,
      totalTimeout: timeout > const Duration(seconds: 30)
          ? const Duration(seconds: 30)
          : timeout,
    );
    String imageCause(PublicImageLoadFailure rejected) => switch (rejected) {
      PublicImageLoadFailure.httpStatus => AgentFaultClassifier.httpCode(
        transport.statusCode!,
      ),
      PublicImageLoadFailure.blockedUrl ||
      PublicImageLoadFailure.blockedRedirect => 'permission_denied',
      PublicImageLoadFailure.redirectLimit => 'redirect_limit',
      PublicImageLoadFailure.invalidRedirect ||
      PublicImageLoadFailure.invalidDataUrl => 'invalid_arguments',
      PublicImageLoadFailure.unsupportedImageMime ||
      PublicImageLoadFailure.imageMimeMismatch => 'unsupported_format',
      PublicImageLoadFailure.imageTooLarge ||
      PublicImageLoadFailure.decodedImageTooLarge => 'too_large',
      PublicImageLoadFailure.receiveTimeout ||
      PublicImageLoadFailure.totalTimeout => 'timed_out',
      PublicImageLoadFailure.cancelled => 'cancelled',
      PublicImageLoadFailure.invalidContentLength ||
      PublicImageLoadFailure.contentLengthMismatch ||
      PublicImageLoadFailure.invalidImageBody => 'parse_failed',
      PublicImageLoadFailure.bodyReadFailed => 'network_failed',
    };
    AgentCapabilityResult imageFailure(PublicImageLoadFailure rejected) {
      // Keep existing model/stored-result tokens separate from diagnostic causes.
      final code = switch (rejected) {
        PublicImageLoadFailure.httpStatus ||
        PublicImageLoadFailure.redirectLimit ||
        PublicImageLoadFailure.blockedRedirect ||
        PublicImageLoadFailure.invalidRedirect => 'image_http_status',
        PublicImageLoadFailure.unsupportedImageMime =>
          'image_unsupported_format',
        PublicImageLoadFailure.imageTooLarge ||
        PublicImageLoadFailure.decodedImageTooLarge => 'image_too_large',
        PublicImageLoadFailure.receiveTimeout ||
        PublicImageLoadFailure.totalTimeout => 'timed_out',
        PublicImageLoadFailure.cancelled => 'cancelled',
        _ => 'image_fetch_failed',
      };
      return failure(
        code,
        fault: AgentFaultClassifier.result(
          {'error_type': imageCause(rejected)},
          error: code,
          origin: 'vision_url.fetch',
        ),
      );
    }

    AgentCapabilityResult unexpected(Object error) {
      final fault = AgentFaultClassifier.exception(
        error,
        origin: 'vision_url.fetch',
        fallbackCode: 'image_fetch_failed',
      );
      return failure('image_fetch_failed', fault: fault);
    }

    AgentCapabilityResult? result;
    try {
      operation.requireCurrent();
      loading = loader.load(raw, cancellation: cancellation);
      final image = await operation.wait(loading);
      operation.requireCurrent();
      result = AgentCapabilityResult.ok(
        {'url': raw, 'question': call.arguments['question']},
        imageAttachments: [
          AgentCapabilityImageAttachment(
            base64Data: base64Encode(image.bytes),
            mimeType: image.mimeType,
            fileName: 'web-image',
          ),
        ],
      );
      // log-hygiene: ignore Typed capability failure is returned to the kernel/tool caller.
    } on VisionUrlReadDeadline {
      result = failure('timed_out');
      // log-hygiene: ignore Typed capability failure is returned to the kernel/tool caller.
    } on AgentCapabilityCancelledException {
      result = failure('cancelled');
      // log-hygiene: ignore The loader's validated rejection is returned to the kernel/tool caller.
    } on PublicImageLoadException catch (error) {
      result = imageFailure(error.failure);
      // log-hygiene: ignore Typed capability failure is returned to the kernel/tool caller.
    } on PublicUrlFetchCancelled {
      result = failure('cancelled');
      // log-hygiene: ignore Typed fetch deadline is returned to the kernel/tool caller.
    } on TimeoutException {
      result = failure('timed_out');
      // log-hygiene: ignore The response-close refusal is returned to the kernel/tool caller.
    } on _VisionResponseCloseFailure {
      result = failure('image_cleanup_failed');
      // log-hygiene: ignore Unexpected fetch refusal is returned to the kernel/tool caller.
    } on Object catch (error) {
      result = unexpected(error);
    } finally {
      cancellation.cancel();
      // Retain the actual loader until its admitted header request, response,
      // body subscription and native image decode/cleanup have all settled.
      try {
        await loading;
        // log-hygiene: ignore The primary validated loader failure is already returned above.
      } on PublicImageLoadException catch (error) {
        result ??= imageFailure(error.failure);
        // log-hygiene: ignore The joined response-close refusal is returned to the kernel/tool caller.
      } on _VisionResponseCloseFailure {
        result = failure('image_cleanup_failed');
        // log-hygiene: ignore The primary fetch failure is already returned above.
      } on Object catch (error) {
        result ??= unexpected(error);
      }
    }
    try {
      operation.requireCurrent();
      // log-hygiene: ignore Whole-deadline expiry denies publication after real cleanup joins.
    } on VisionUrlReadDeadline {
      result = failure('timed_out');
      // log-hygiene: ignore Retired turn/request authority denies image publication after cleanup joins.
    } on AgentCapabilityCancelledException {
      result = failure('cancelled');
    } finally {
      operation.dispose();
    }
    call.throwIfCancelled();
    return result ?? failure('image_fetch_failed');
  }
}

// Keep response-close failures distinct from fetch failures: the loader future
// owns both phases, and joining it again can rethrow the original DNS refusal.
class _VisionUrlFetchTransport extends PublicUrlFetchTransport {
  _VisionUrlFetchTransport(this.delegate);

  final PublicUrlFetchTransport delegate;
  int? statusCode;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    final response = await delegate.get(
      uri,
      cancellationSignal: cancellationSignal,
    );
    statusCode = response.statusCode;
    return PublicUrlFetchResponse(
      uri: response.uri,
      statusCode: response.statusCode,
      body: response.body,
      isBodyDecompressed: response.isBodyDecompressed,
      headerReader: response.header,
      close: () async {
        try {
          await response.close();
        } on Object {
          throw const _VisionResponseCloseFailure();
        }
      },
    );
  }
}

class _VisionResponseCloseFailure implements Exception {
  const _VisionResponseCloseFailure();
}

/// Decodes a bounded inline image without opening a workspace file or URL.
class RuntimeVisionDataExecutor implements AgentCapabilityExecutor {
  const RuntimeVisionDataExecutor(this.contexts);

  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_vision_analyze_data',
    description: 'Attach one inline image to the model.',
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.moderate,
    parameters: {
      'type': 'object',
      'required': ['data_url'],
      'properties': {
        'data_url': {'type': 'string'},
        'question': {'type': 'string'},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    if (contexts.lookup(call.run.id) == null) {
      return _visionFailure(
        'runtime_context_missing',
        'Runtime context missing.',
      );
    }
    final raw = call.arguments['data_url'];
    if (raw is! String) {
      return _visionFailure('invalid_arguments', 'Invalid inline image.');
    }
    if (raw.length > 14 * 1024 * 1024) {
      return _visionFailure('too_large', 'Inline image is too large.');
    }
    final separator = raw.indexOf(',');
    if (separator < 5 || !raw.startsWith('data:image/')) {
      return _visionFailure('invalid_arguments', 'Invalid inline image.');
    }
    final mime = raw.substring(5, separator).replaceFirst(';base64', '');
    if (!raw.substring(0, separator).endsWith(';base64') ||
        !{
          'image/png',
          'image/jpeg',
          'image/webp',
          'image/gif',
        }.contains(mime)) {
      return _visionFailure('unsupported_format', 'Unsupported inline image.');
    }
    try {
      final bytes = base64Decode(raw.substring(separator + 1));
      if (bytes.length > 10 * 1024 * 1024) {
        return _visionFailure('too_large', 'Inline image is too large.');
      }
      return AgentCapabilityResult.ok(
        {'question': call.arguments['question']},
        imageAttachments: [
          AgentCapabilityImageAttachment(
            base64Data: base64Encode(bytes),
            mimeType: mime,
            fileName: 'inline-image',
          ),
        ],
      );
      // log-hygiene: ignore invalid image encoding is returned in the tool result.
    } on FormatException {
      return _visionFailure('invalid_arguments', 'Invalid inline image.');
    }
  }
}
