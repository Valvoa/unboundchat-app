// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../features/models/domain/model_capability.dart';
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// A provider refused a request because the model lacks an input capability.
class CapabilityRejection {
  const CapabilityRejection({required this.modelKey, required this.capability});

  /// `UnifiedModel.uniqueKey` of the rejecting model (`provider:id`).
  final String modelKey;
  final ModelCapability capability;
}

/// `UnifiedModel.uniqueKey` for a direct-provider request.
///
/// Services cannot import the model catalog (it imports them), so the provider
/// segment is spelled here and pinned to `ApiProviderType.name` by tests.
String capabilityModelKey(String providerName, String modelId) =>
    '$providerName:$modelId';

/// Classifies provider error bodies into rejected input capabilities.
///
/// Only an input the request actually carried can be blamed, and only by an
/// explicit "not supported" phrase: a malformed image or an oversized PDF is
/// not a capability verdict and must never switch a capability off.
abstract final class CapabilityErrorClassifier {
  static const _statusCodes = {400, 415, 422, 500};

  static const _unsupported =
      r'(not supported|not enabled|unsupported by (?:this|the) model|'
      r'only supported by certain models|is not available for this model)';
  static const _denies =
      r"(?:does not|doesn't|do not|don't|cannot|can't) "
      r'(?:support|accept|handle)';

  // Format, size and encoding complaints are about the payload, not the
  // model: "image format not supported" must not turn vision off.
  static final _payloadComplaint = RegExp(
    r'\b(format|formats|mime|size|too large|exceeds?|corrupt(ed)?|decode|'
    r'base64|dimensions|resolution|page limit)\b',
  );

  static final _patterns = <ModelCapability, List<RegExp>>{
    ModelCapability.vision: [
      RegExp(r'\b(image|images|vision|image_url)\b[^.]{0,40}' + _unsupported),
      RegExp(_denies + r'[^.]{0,20}\b(image|images|vision)\b'),
      RegExp(r'not an? (multimodal|vision) model'),
      RegExp(r'\bmmproj\b'),
    ],
    ModelCapability.audio: [
      RegExp(r'\b(audio|input_audio)\b[^.]{0,40}' + _unsupported),
      RegExp(_denies + r'[^.]{0,20}\baudio\b'),
      RegExp(r"invalid value: 'input_audio'"),
    ],
    ModelCapability.files: [
      RegExp(
        r'\b(pdf|pdfs|document|documents|file input|file)\b[^.]{0,40}' +
            _unsupported,
      ),
      RegExp(
        _denies + r'[^.]{0,20}\b(pdf|pdfs|documents?|file inputs?|files)\b',
      ),
      RegExp(r"invalid value: 'file'"),
    ],
    ModelCapability.tools: [
      RegExp(
        r'\b(tools|tool use|tool calling|function calling|functions)\b'
        '[^.]{0,40}$_unsupported',
      ),
      RegExp(
        _denies + r'[^.]{0,20}\b(tools|tool use|function calling|functions)\b',
      ),
    ],
  };

  /// Capabilities in [requested] that the error body says the model lacks.
  static Set<ModelCapability> classify({
    required int? statusCode,
    required String body,
    required Set<ModelCapability> requested,
  }) {
    if (requested.isEmpty || !_statusCodes.contains(statusCode)) return {};
    final text = body.toLowerCase();
    if (_payloadComplaint.hasMatch(text)) return {};
    return {
      for (final capability in requested)
        if (_patterns[capability]!.any((pattern) => pattern.hasMatch(text)))
          capability,
    };
  }
}

/// Inputs carried by OpenAI-compatible chat messages (`content` part lists)
/// plus tool definitions.
Set<ModelCapability> requestedCapabilitiesFromChatMessages(
  Iterable<Object?> messages, {
  bool tools = false,
}) {
  final requested = <ModelCapability>{if (tools) ModelCapability.tools};
  for (final message in messages) {
    final content = message is Map ? message['content'] : null;
    if (content is! List) continue;
    for (final part in content) {
      if (part is! Map) continue;
      switch (part['type']) {
        case 'image_url':
          requested.add(ModelCapability.vision);
        case 'input_audio':
          requested.add(ModelCapability.audio);
        case 'file':
          requested.add(ModelCapability.files);
      }
    }
  }
  return requested;
}

/// Inputs carried as inline media, classified by MIME type.
Set<ModelCapability> requestedCapabilitiesFromMimeTypes(
  Iterable<String> mimeTypes,
) {
  final requested = <ModelCapability>{};
  for (final mimeType in mimeTypes) {
    final lower = mimeType.toLowerCase();
    if (lower.startsWith('image/')) {
      requested.add(ModelCapability.vision);
    } else if (lower.startsWith('audio/')) {
      requested.add(ModelCapability.audio);
    } else {
      requested.add(ModelCapability.files);
    }
  }
  return requested;
}

/// Delivers capability rejections from the transport layer to the persisted
/// override store.
///
/// Services sit below the model catalog and cannot reach its providers, so
/// the providers that construct them inject the app's reporter
/// ([capabilityRejectionReporterProvider]) and
/// `modelCapabilityOverridesProvider` subscribes to it.
class CapabilityRejectionReporter {
  CapabilityRejectionReporter();

  final _controller = StreamController<CapabilityRejection>.broadcast();

  Stream<CapabilityRejection> get rejections => _controller.stream;

  Future<void> close() => _controller.close();

  void report(CapabilityRejection rejection) {
    AppLogger.instance.event(
      LogEvents.modelCapabilityRejectionObserved,
      fields: {
        'modelId': LogValue.token(rejection.modelKey),
        'capability': LogValue.token(rejection.capability.key),
      },
    );
    _controller.add(rejection);
  }

  /// Classifies a failed request and reports each rejected capability.
  ///
  /// Never throws: the caller is already handling a provider failure, and a
  /// missed classification only leaves detection as it was.
  Future<Set<ModelCapability>> reportDioFailure(
    DioException error, {
    required String modelKey,
    required Set<ModelCapability> requested,
  }) async {
    final response = error.response;
    if (requested.isEmpty || response == null) return const {};
    final body = await readBoundedErrorBody(
      response,
      onFailure: LogEvents.modelCapabilityRejectionDegraded,
      fields: {
        'modelId': LogValue.token(modelKey),
        'phase': LogValue.token('error_body_read'),
      },
    );
    return reportErrorBody(
      statusCode: response.statusCode,
      body: body,
      modelKey: modelKey,
      requested: requested,
    );
  }

  /// Classifies an error the provider sent as data (for example an error
  /// object Google streams inside a 200 response) and reports each rejected
  /// capability.
  Set<ModelCapability> reportErrorBody({
    required int? statusCode,
    required String body,
    required String modelKey,
    required Set<ModelCapability> requested,
  }) {
    final rejected = CapabilityErrorClassifier.classify(
      statusCode: statusCode,
      body: body,
      requested: requested,
    );
    for (final capability in rejected) {
      report(CapabilityRejection(modelKey: modelKey, capability: capability));
    }
    return rejected;
  }
}

const _errorBodyReadBudget = Duration(seconds: 2);
const _maxErrorBodyBytes = 16 * 1024;

/// Reads a failed response's body as text, bounded to 16 KiB and two
/// seconds so a stalled error stream never holds up failure handling.
///
/// A streamed body ([ResponseType.stream]) is single-subscription, so it is
/// replaced with an in-memory body holding exactly the bytes read, even after
/// a timeout or a stream error: the service's own error mapping and any later
/// reader see the same text instead of an already-listened stream.
Future<String> readBoundedErrorBody(
  Response<dynamic> response, {
  required LogEvent onFailure,
  Map<String, LogValue> fields = const {},
}) async {
  final data = response.data;
  if (data is ResponseBody) {
    final bytes = <int>[];
    final done = Completer<void>();
    final subscription = data.stream.listen(
      (chunk) {
        bytes.addAll(chunk);
        if (bytes.length >= _maxErrorBodyBytes && !done.isCompleted) {
          done.complete();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.modelCapabilityStreamTimedOut
              : LogEvents.modelCapabilityStreamDegraded,
          fields: asyncFailureFields(
            error,
            source: 'capability_error_classifier',
            operation: 'read_bounded_error_body',
            category: 'model',
          ),
        );

        if (!done.isCompleted) done.completeError(error, stackTrace);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    await boundedOr<void>(
      done.future,
      fallback: null,
      within: _errorBodyReadBudget,
      onFailure: onFailure,
      fields: fields,
    );
    await subscription.cancel();
    final kept = bytes.length > _maxErrorBodyBytes
        ? bytes.sublist(0, _maxErrorBodyBytes)
        : bytes;
    response.data = ResponseBody.fromBytes(
      kept,
      data.statusCode,
      statusMessage: data.statusMessage,
      headers: data.headers,
      isRedirect: data.isRedirect,
    );
    return utf8.decode(kept, allowMalformed: true);
  }
  if (data is String) return data;
  if (data is Map || data is List) return jsonEncode(data);
  return '';
}

/// The error payload of [error] for a service's own error mapping.
///
/// A streamed body is read with [readBoundedErrorBody] and JSON-decoded, so
/// the provider's message reaches the user instead of a generic "Request
/// failed"; a body Dio already parsed is returned as is. Undecodable text is
/// returned raw for the caller to ignore or show.
Future<Object?> providerErrorPayload(
  DioException error, {
  required String provider,
}) async {
  final response = error.response;
  if (response == null) return null;
  if (response.data is! ResponseBody) return response.data;
  final text = await readBoundedErrorBody(
    response,
    onFailure: LogEvents.apiProviderDegraded,
    fields: {
      'operation': LogValue.token('error_body_read'),
      'provider': LogValue.token(provider),
    },
  );
  final trimmed = text.trimLeft();
  if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) return text;
  try {
    return jsonDecode(trimmed);
  } on FormatException catch (formatError) {
    // A truncated or non-JSON body: the caller falls back to its generic
    // message for this status.
    AppLogger.instance.event(
      LogEvents.apiErrorBodyReadTrace,
      fields: {'provider': LogValue.token(provider)},
      error: formatError,
    );
    return text;
  }
}

/// The app-wide rejection channel shared by every direct-provider service.
final capabilityRejectionReporterProvider =
    Provider<CapabilityRejectionReporter>((ref) {
      final reporter = CapabilityRejectionReporter();
      ref.onDispose(reporter.close);
      return reporter;
    });
