// SPDX-License-Identifier: MIT
/// How the owner authorizes model access. Secrets are stored separately.
enum ModelAccessKind { savedOpenRouterKey, openRouterKey, subscription, apiKey }

/// Durable setup evidence, independent of the presentation stage.
enum ModelAccessState {
  idle,
  saving,
  restarting,
  verifying,
  verified,
  savedRestartFailed,
  savedUnverified,
  unknown,
}

class ModelAccessChoice {
  const ModelAccessChoice({
    required this.kind,
    required this.provider,
    required this.requestId,
    required this.defaultRequestId,
    this.delivered = false,
    this.keyVersion,
    this.modelId,
    this.verifyRequestId,
    this.deliveryState = ModelAccessState.idle,
    this.verificationReason,
    this.credentialRevision,
    this.completedAt,
    this.lastReverifiedAt,
  });
  final ModelAccessKind kind;
  final String provider;
  final String requestId;
  final String defaultRequestId;
  final bool delivered;
  final String? keyVersion;
  final String? modelId;
  final String? verifyRequestId;
  final ModelAccessState deliveryState;
  final String? verificationReason;
  final String? credentialRevision;
  final DateTime? completedAt;
  final DateTime? lastReverifiedAt;
  String get verificationReasonToken => switch (verificationReason) {
    'verified' ||
    'auth_failed' ||
    'no_credit' ||
    'model_unavailable' ||
    'rate_limited' ||
    'provider_outage' => verificationReason!,
    _ => 'unknown',
  };
  bool get needsModel =>
      provider == 'openrouter' && (modelId == null || modelId!.isEmpty);

  ModelAccessChoice progress(ModelAccessState state) => ModelAccessChoice(
    kind: kind,
    keyVersion: keyVersion,
    provider: provider,
    requestId: requestId,
    defaultRequestId: defaultRequestId,
    delivered: delivered,
    modelId: modelId,
    verifyRequestId: verifyRequestId,
    lastReverifiedAt: lastReverifiedAt,
    deliveryState: state,
  );

  ModelAccessChoice withRequestId(String id) => ModelAccessChoice(
    kind: kind,
    keyVersion: keyVersion,
    provider: provider,
    requestId: id,
    defaultRequestId: defaultRequestId,
    delivered: delivered,
    modelId: modelId,
    verifyRequestId: verifyRequestId,
    lastReverifiedAt: lastReverifiedAt,
    deliveryState: deliveryState,
    verificationReason: verificationReason,
    credentialRevision: credentialRevision,
    completedAt: completedAt,
  );

  ModelAccessChoice withVerifyRequestId(String id) => ModelAccessChoice(
    kind: kind,
    keyVersion: keyVersion,
    provider: provider,
    requestId: requestId,
    defaultRequestId: defaultRequestId,
    delivered: delivered,
    modelId: modelId,
    verifyRequestId: id,
    lastReverifiedAt: lastReverifiedAt,
    deliveryState: deliveryState,
    verificationReason: verificationReason,
    credentialRevision: credentialRevision,
    completedAt: completedAt,
  );

  ModelAccessChoice withReverificationAt(DateTime at) => ModelAccessChoice(
    kind: kind,
    keyVersion: keyVersion,
    provider: provider,
    requestId: requestId,
    defaultRequestId: defaultRequestId,
    delivered: delivered,
    modelId: modelId,
    verifyRequestId: verifyRequestId,
    deliveryState: deliveryState,
    verificationReason: verificationReason,
    credentialRevision: credentialRevision,
    completedAt: completedAt,
    lastReverifiedAt: at,
  );

  ModelAccessChoice complete({
    ModelAccessState state = ModelAccessState.verified,
    String? reason,
    String? effectiveProvider,
    String? effectiveModel,
    String? revision,
    DateTime? at,
  }) => ModelAccessChoice(
    kind: kind,
    keyVersion: keyVersion,
    provider: effectiveProvider ?? provider,
    requestId: requestId,
    defaultRequestId: defaultRequestId,
    delivered: true,
    modelId: effectiveModel ?? modelId,
    verifyRequestId: verifyRequestId,
    lastReverifiedAt: lastReverifiedAt,
    deliveryState: state,
    verificationReason: reason,
    credentialRevision: revision,
    completedAt: at ?? DateTime.now().toUtc(),
  );

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'keyVersion': keyVersion,
    'provider': provider,
    'requestId': requestId,
    'defaultRequestId': defaultRequestId,
    'delivered': delivered,
    'modelId': modelId,
    'verifyRequestId': verifyRequestId,
    'deliveryState': deliveryState.name,
    'verificationReason': verificationReason,
    'credentialRevision': credentialRevision,
    'completedAt': completedAt?.toIso8601String(),
    'lastReverifiedAt': lastReverifiedAt?.toIso8601String(),
  };

  factory ModelAccessChoice.fromJson(Map<String, dynamic> value) =>
      ModelAccessChoice(
        kind: ModelAccessKind.values.byName(value['kind'] as String),
        keyVersion: value['keyVersion'] as String?,
        provider: value['provider'] as String,
        requestId: value['requestId'] as String,
        defaultRequestId: value['defaultRequestId'] as String,
        delivered: value['delivered'] as bool? ?? false,
        modelId: value['modelId'] as String?,
        verifyRequestId: value['verifyRequestId'] as String?,
        deliveryState: ModelAccessState.values.byName(
          value['deliveryState'] as String? ?? 'idle',
        ),
        verificationReason: value['verificationReason'] as String?,
        credentialRevision: value['credentialRevision'] as String?,
        completedAt: DateTime.tryParse(value['completedAt'] as String? ?? ''),
        lastReverifiedAt: DateTime.tryParse(
          value['lastReverifiedAt'] as String? ?? '',
        ),
      );
}

abstract interface class ByocModelAccessStore {
  Future<ModelAccessChoice?> read(String operationId);
  Future<void> save(String operationId, ModelAccessChoice choice);
  Future<String?> readKey(String operationId, {String? version});
  Future<void> saveKey(String operationId, String key, {String? version});
  Future<void> deleteKey(String operationId);
}
