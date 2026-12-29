// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import 'ai_transfer_consent.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
export 'ai_transfer_consent.dart' show AiTransferConsentOperation;
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';

/// Content sends carry an explicit purpose; metadata probes carry no content.
const aiTransferPurposeOption = 'unbound.aiTransferPurpose';
const aiTransferOperationOption = 'unbound.aiTransferOperation';
const aiTransferSourceDataOption = 'unbound.aiTransferSourceData';

/// Explicit, content-free policy fence evaluated at the final transport handoff.
/// Clients omit it only when no caller-owned policy applies.
const aiTransferRequestCurrentOption = 'unbound.requestIsCurrent';
const _admissionPermitOption = 'unbound.aiTransferPermit';

/// Non-retryable admission outcome, deliberately free of request content.
enum AiTransferAdmissionFailure {
  permissionRequired,
  contextChanged,

  /// The selected recipient cannot honor the saved zero-retention policy.
  retentionUnavailable,
  unavailable,
}

/// Content-free refusal propagated through Dio before an AI payload is sent.
/// Callers distinguish unavailable authority from a permission-required outcome
/// using [reason], without exposing provider response bodies or credentials.
final class AiTransferAdmissionException
    with LoggableError
    implements Exception {
  const AiTransferAdmissionException(this.reason);
  final AiTransferAdmissionFailure reason;
  @override
  String get errorCode => switch (reason) {
    AiTransferAdmissionFailure.permissionRequired =>
      AppErrorCode.aiTransferPermissionRequired,
    AiTransferAdmissionFailure.contextChanged =>
      AppErrorCode.aiTransferContextChanged,
    AiTransferAdmissionFailure.retentionUnavailable =>
      AppErrorCode.aiTransferRetentionUnavailable,
    AiTransferAdmissionFailure.unavailable =>
      AppErrorCode.aiTransferUnavailable,
  };

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.token(switch (reason) {
      AiTransferAdmissionFailure.permissionRequired => 'permission_required',
      AiTransferAdmissionFailure.contextChanged => 'context_changed',
      AiTransferAdmissionFailure.retentionUnavailable =>
        'retention_unavailable',
      AiTransferAdmissionFailure.unavailable => 'policy_unavailable',
    }),
  };

  @override
  String toString() => 'AI transfer admission: ${reason.name}';
}

/// One immutable route snapshot shared by foreground disclosure and admission.
final class AiTransferRoute {
  AiTransferRoute({
    required this.destination,
    required List<AiTransferRecipient> recipients,
    required this.routingContext,
    this.pdfEngine,
    this.automaticPdfOcr = false,
    List<String> providerTags = const [],
  }) : recipients = List.unmodifiable(recipients),
       providerTags = List.unmodifiable(providerTags);
  final String destination;
  final List<AiTransferRecipient> recipients;
  final String routingContext;
  final List<String> providerTags;
  final String? pdfEngine;
  final bool automaticPdfOcr;

  AiTransferConsentScope scope(
    AiTransferPurpose purpose,
    Set<AiTransferData> data,
  ) => AiTransferConsentScope(
    destination: destination,
    purpose: purpose,
    data: data,
    disclosureRevision: 1,
    configurationGeneration: 'apple-ai-sharing-v2',
    routingContext: routingContext,
    recipients: recipients,
  );
}

/// Existing clients inject their account, partition and live credential fence.
/// No credential values enter the policy or durable scope.
final class AiTransferClientAdmission {
  AiTransferClientAdmission({
    required this.service,
    required this.authorityIsCurrent,
  });
  final AiTransferConsentService service;
  final Future<bool> Function() authorityIsCurrent;

  Future<void> requireCurrent() async {
    if (!await authorityIsCurrent().timeout(InteractionBudgets.network)) {
      service.invalidatePendingReviews();
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
  }

  Future<AiTransferConsentPermit> admit(AiTransferConsentScope scope) async {
    await requireCurrent();
    final permit = await service.admissionPermit(scope);
    if (permit == null) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.permissionRequired,
      );
    }
    await requireCurrent();
    if (!service.isPermitCurrent(permit)) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    return permit;
  }
}

/// Guards the final HTTP payload, including retries and helper calls. Standalone
/// Apple clients without an injected authority deny content rather than bypass.
final class AiTransferAdmissionInterceptor extends Interceptor {
  AiTransferAdmissionInterceptor({
    required this.admission,
    required this.resolveRoute,
    bool? enabled,
  }) : enabled = enabled ?? (Platform.isIOS || Platform.isMacOS);
  final AiTransferClientAdmission? admission;
  final Future<AiTransferRoute> Function(Map<String, dynamic> body)
  resolveRoute;
  final bool enabled;

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    if (!enabled || options.method.toUpperCase() != 'POST') {
      handler.next(options);
      return;
    }
    try {
      final authority = admission;
      final purpose = options.extra[aiTransferPurposeOption];
      final operation = options.extra[aiTransferOperationOption];
      if (authority == null ||
          purpose is! AiTransferPurpose ||
          operation is! AiTransferConsentOperation ||
          !authority.service.isOperationCurrent(operation)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        );
      }
      final raw = options.data is String
          ? jsonDecode(options.data as String)
          : options.data;
      if (raw is! Map<String, dynamic>) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        );
      }
      await authority.requireCurrent();
      final route = await resolveRoute(raw);
      final permit = await authority.admit(
        route.scope(purpose, _requestCategories(options, raw, purpose)),
      );
      if (!authority.service.isOperationCurrent(operation) ||
          !authority.service.isPermitCurrent(permit) ||
          (options.cancelToken?.isCancelled ?? false)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      if (route.pdfEngine != null) {
        final plugins = raw['plugins'];
        raw['plugins'] = [
          if (plugins is List)
            ...plugins.where(
              (plugin) => plugin is! Map || plugin['id'] != 'file-parser',
            ),
          {
            'id': 'file-parser',
            'pdf': {'engine': route.pdfEngine},
          },
        ];
      }
      if (route.providerTags.isNotEmpty) {
        final existing = raw['provider'];
        if (existing != null && existing is! Map<String, dynamic>) {
          throw const AiTransferAdmissionException(
            AiTransferAdmissionFailure.unavailable,
          );
        }
        raw['provider'] = {
          ...?existing as Map<String, dynamic>?,
          'only': route.providerTags,
        };
        options.data = options.data is String ? jsonEncode(raw) : raw;
      }
      // A redirect response is not authority to forward private content to a
      // different endpoint. Apple callers configure the final recipient URL.
      options.followRedirects = false;
      options.extra[_admissionPermitOption] = (
        authority: authority,
        operation: operation,
        permit: permit,
        uri: options.uri,
        resolveRoute: resolveRoute,
      );
      handler.next(options);
      // log-hygiene: ignore handler.reject propagates typed admission failure to caller
    } catch (error, stackTrace) {
      handler.reject(
        DioException(
          requestOptions: options,
          error: error is AiTransferAdmissionException
              ? error
              : const AiTransferAdmissionException(
                  AiTransferAdmissionFailure.unavailable,
                ),
          stackTrace: stackTrace,
          type: DioExceptionType.cancel,
          message: 'AI transfer admission unavailable',
        ),
      );
    }
  }
}

/// Final dispatch fence runs after all interceptors, including async diagnostics.
/// The delegate receives no body until live authority and saved permission agree.
final class AiTransferAdmissionAdapter implements HttpClientAdapter {
  AiTransferAdmissionAdapter(
    this.delegate, {
    bool? enabled,
    this.finalAdmission,
  }) : enabled = enabled ?? (Platform.isIOS || Platform.isMacOS);
  final HttpClientAdapter delegate;
  final bool enabled;

  /// Platform-independent endpoint authority at the final adapter boundary.
  final Future<void> Function(RequestOptions)? finalAdmission;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final endpointAdmission = finalAdmission;
    if (endpointAdmission != null) await endpointAdmission(options);
    if (enabled && options.method.toUpperCase() == 'POST') {
      final proof = options.extra[_admissionPermitOption];
      if (proof
          is! ({
            AiTransferClientAdmission authority,
            AiTransferConsentOperation operation,
            AiTransferConsentPermit permit,
            Uri uri,
            Future<AiTransferRoute> Function(Map<String, dynamic>) resolveRoute,
          })) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        );
      }
      if (proof.uri != options.uri ||
          !identical(
            options.extra[aiTransferOperationOption],
            proof.operation,
          ) ||
          !proof.authority.service.isOperationCurrent(proof.operation)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      final raw = options.data is String
          ? jsonDecode(options.data as String)
          : options.data;
      if (raw is! Map<String, dynamic> ||
          options.extra[aiTransferPurposeOption] !=
              proof.permit.scope.purpose) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      final route = await proof.resolveRoute(raw);
      final actualScope = route.scope(
        proof.permit.scope.purpose,
        _requestCategories(options, raw, proof.permit.scope.purpose),
      );
      if (actualScope.routingContext != proof.permit.scope.routingContext ||
          actualScope.recipientFingerprint !=
              proof.permit.scope.recipientFingerprint ||
          !proof.permit.scope.data.containsAll(actualScope.data)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
      if (route.providerTags.isNotEmpty) {
        final provider = raw['provider'];
        final only = provider is Map ? provider['only'] : null;
        if (only is! List ||
            only.length != route.providerTags.length ||
            !only.toSet().containsAll(route.providerTags)) {
          throw const AiTransferAdmissionException(
            AiTransferAdmissionFailure.contextChanged,
          );
        }
      }
      if (route.pdfEngine != null) {
        final plugins = raw['plugins'];
        final parsers = plugins is List
            ? plugins
                  .where(
                    (plugin) => plugin is Map && plugin['id'] == 'file-parser',
                  )
                  .toList()
            : const [];
        final parser = parsers.length == 1 ? parsers.single : null;
        final pdf = parser is Map ? parser['pdf'] : null;
        if (pdf is! Map || pdf['engine'] != route.pdfEngine) {
          throw const AiTransferAdmissionException(
            AiTransferAdmissionFailure.contextChanged,
          );
        }
      }
      await proof.authority.requireCurrent();
      if (!proof.authority.service.isOperationCurrent(proof.operation) ||
          !proof.authority.service.isPermitCurrent(proof.permit) ||
          (options.cancelToken?.isCancelled ?? false)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
    }
    if (enabled && options.method.toUpperCase() == 'POST') {
      options.followRedirects = false;
    }
    if (options.extra.containsKey(aiTransferRequestCurrentOption)) {
      final guard = options.extra[aiTransferRequestCurrentOption];
      var current = false;
      if (guard is bool Function()) {
        try {
          current = guard();
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.uiPrivacySettingBlocked,
            fields: {
              'setting': LogValue.token('ai_transfer_admission'),
              'reason': LogValue.token('transport_guard_failed'),
              'failureType': LogValue.errorType(error),
            },
          );
          current = false;
        }
      }
      if (!current || (options.cancelToken?.isCancelled ?? false)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }
    }
    // No await may separate the final policy check from delegate admission.
    return delegate.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) => delegate.close(force: force);
}

Set<AiTransferData> _requestCategories(
  RequestOptions options,
  Map<String, dynamic> raw,
  AiTransferPurpose purpose,
) {
  final source = options.extra[aiTransferSourceDataOption];
  if (source != null && source is! Set<AiTransferData>) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.unavailable,
    );
  }
  return {
    ...aiTransferPayloadCategories(raw, purpose),
    ...?source as Set<AiTransferData>?,
  };
}

/// Examines category markers only; never retains, hashes or logs payload data.
Set<AiTransferData> aiTransferPayloadCategories(
  Map<String, dynamic> body,
  AiTransferPurpose purpose,
) {
  final result = <AiTransferData>{
    AiTransferData.text,
    AiTransferData.instructions,
  };
  if (purpose == AiTransferPurpose.agent) {
    result.addAll({
      AiTransferData.history,
      AiTransferData.memory,
      AiTransferData.document,
      AiTransferData.toolResult,
    });
  }
  void inspect(Object? value) {
    if (value is List) {
      for (final entry in value) {
        inspect(entry);
      }
    } else if (value is Map) {
      final role = value['role'];
      if (role == 'assistant' || role == 'model') {
        result.add(AiTransferData.history);
      }
      if (role == 'tool' || value.containsKey('tool_calls')) {
        result.add(AiTransferData.toolResult);
      }
      final function = value['function'];
      if (function is Map &&
          function['name'] is String &&
          (function['name'] as String).startsWith('memory_')) {
        result.add(AiTransferData.memory);
      }
      final type = value['type'];
      if (type == 'image_url' || type == 'image') {
        result.add(AiTransferData.image);
      }
      if (type == 'file') {
        result.addAll({AiTransferData.document, AiTransferData.image});
      }
      if (type == 'input_audio' || type == 'audio') {
        result.add(AiTransferData.audio);
      }
      final inline = value['inline_data'] ?? value['inlineData'];
      if (inline is Map) {
        final mime = inline['mime_type'] ?? inline['mimeType'];
        if (mime is String) {
          result.add(
            mime.startsWith('image/')
                ? AiTransferData.image
                : mime.startsWith('audio/')
                ? AiTransferData.audio
                : AiTransferData.document,
          );
        }
      }
      for (final key in [
        'content',
        'contents',
        'messages',
        'parts',
        'tool_calls',
      ]) {
        inspect(value[key]);
      }
    }
  }

  final messages = body['messages'] ?? body['contents'];
  if (messages is List &&
      messages
              .where((message) => message is Map && message['role'] != 'system')
              .length >
          1) {
    result.add(AiTransferData.history);
  }
  inspect(body);
  return result;
}

/// Only public routing configuration may be supplied here, never payloads/keys.
String aiTransferRoutingFingerprint(Object configuration) =>
    sha256.convert(utf8.encode(jsonEncode(configuration))).toString();

/// Direct provider identity excludes URL credentials, query and private paths.
AiTransferRoute directAiTransferRoute({
  required String id,
  required String name,
  required String baseUrl,
  String? endpointId,
  String? routingRevision,
}) {
  if (id == 'self-hosted' && (endpointId == null || routingRevision == null)) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.unavailable,
    );
  }
  final uri = Uri.parse(baseUrl);
  if (!const {'https', 'http'}.contains(uri.scheme) || uri.host.isEmpty) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.unavailable,
    );
  }
  final origin = Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
  ).toString();
  return AiTransferRoute(
    destination: id == 'self-hosted' ? origin : id,
    recipients: [
      AiTransferRecipient(
        id: id == 'self-hosted' ? 'self-hosted:$endpointId' : id,
        name: id == 'self-hosted' ? uri.host : name,
      ),
    ],
    routingContext: aiTransferRoutingFingerprint({
      'recipient': id,
      'origin': origin,
      if (id == 'self-hosted') 'endpoint': endpointId,
      if (id == 'self-hosted') 'revision': routingRevision,
    }),
  );
}
