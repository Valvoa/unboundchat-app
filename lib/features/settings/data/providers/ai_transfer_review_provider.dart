// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/api/codex_service.dart';
import '../../../../services/privacy/ai_transfer_client_admission.dart';
import '../../../../services/privacy/ai_transfer_consent.dart';
import '../../../../services/privacy/ai_transfer_consent_provider.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../self_hosted/data/providers/self_hosted_providers.dart';

export '../../../../services/helpers/helper_model_notifier.dart'
    show helperModelSettingsProvider;
export '../../../../services/privacy/privacy_settings_provider.dart'
    show zdrEnabledProvider;

export '../../../../services/privacy/ai_transfer_consent.dart'
    show
        AiTransferConsentScope,
        AiTransferPurpose,
        AiTransferData,
        AiTransferConsentOperation;
export '../../../../services/privacy/ai_transfer_consent_provider.dart'
    show aiTransferConsentApplePlatformProvider;

/// Conditional context variants share one foreground review without loosening
/// the exact recipient/routing scope used by final dispatch.
enum AiTransferReviewCondition { earlierFilesIncluded, earlierFilesOmitted }

/// Content-free plan supplied before any operation in a foreground bundle.
final class AiTransferReviewRequest {
  const AiTransferReviewRequest({
    required this.modelKey,
    required this.purpose,
    required this.data,
    this.binaryFiles = false,
    this.webSearch = false,
    this.searchEngine,
    this.zdr = false,
    this.optional = false,
    this.condition,
  });
  final String modelKey;
  final AiTransferPurpose purpose;
  final Set<AiTransferData> data;
  final bool binaryFiles;
  final bool webSearch;
  final String? searchEngine;
  final bool zdr;
  final bool optional;
  final AiTransferReviewCondition? condition;
}

final class AiTransferReviewEntry {
  AiTransferReviewEntry(
    this.route,
    this.scope,
    this.admission,
    this.review, {
    this.condition,
  });
  final AiTransferRoute route;
  final AiTransferConsentScope scope;
  final AiTransferClientAdmission admission;
  final AiTransferConsentReview review;
  final AiTransferReviewCondition? condition;
}

/// A pending user review owns its original context and immutable review tickets.
final class AiTransferReviewPlan {
  AiTransferReviewPlan(this.entries, this._isCurrent);
  final List<AiTransferReviewEntry> entries;
  final bool Function() _isCurrent;

  Future<bool> approve() async {
    if (!_isCurrent()) return false;
    for (final entry in entries) {
      await entry.admission.requireCurrent();
      if (!_isCurrent()) return false;
      if (!await entry.admission.service.approve(entry.review)) return false;
    }
    if (!_isCurrent()) return false;
    for (final entry in entries) {
      await entry.admission.admit(entry.scope);
    }
    return _isCurrent();
  }
}

/// Resolves public recipient metadata, never reads or submits message content.
Future<AiTransferReviewPlan?> prepareAiTransferReview(
  ProviderContainer container,
  List<AiTransferReviewRequest> requests, {
  required bool Function() callerIsCurrent,
}) async {
  if (!container.read(aiTransferConsentApplePlatformProvider)) return null;
  final identity = container.read(localDataIdentityProvider);
  bool current() =>
      callerIsCurrent() &&
      container.read(localDataIdentityProvider) == identity;
  final entries = <AiTransferReviewEntry>[];
  final seen = <String>{};
  for (final request in requests) {
    if (!current()) throw StateError('AI transfer review context changed');
    try {
      final separator = request.modelKey.indexOf(':');
      if (separator < 1) throw StateError('AI transfer model unavailable');
      final provider = request.modelKey.substring(0, separator);
      final modelId = request.modelKey.substring(separator + 1);
      AiTransferClientAdmission? admission;
      late AiTransferRoute route;
      switch (provider) {
        case 'openRouter':
          final client = await container.read(
            asyncOpenRouterServiceProvider.future,
          );
          if (client == null) {
            throw StateError('AI transfer client unavailable');
          }
          admission = client.consentAdmission;
          route = await client.resolveTransferRoute({
            'model': modelId,
            if (request.zdr)
              'provider': {'zdr': true, 'data_collection': 'deny'},
            if (request.binaryFiles)
              'messages': [
                {
                  'role': 'user',
                  'content': [
                    {'type': 'file'},
                  ],
                },
              ],
            if (request.webSearch)
              'plugins': [
                {
                  'id': 'web',
                  if (request.searchEngine != null)
                    'engine': request.searchEngine,
                },
              ],
          });
        case 'openAi':
          final client = await container.read(
            asyncOpenAIServiceProvider.future,
          );
          if (client == null) {
            throw StateError('AI transfer client unavailable');
          }
          admission = client.consentAdmission;
          route = client.transferRoute;
        case 'chatGpt':
          final client = await container.read(asyncCodexServiceProvider.future);
          if (client == null) {
            throw StateError('AI transfer client unavailable');
          }
          admission = client.consentAdmission;
          route = client.transferRoute;
        case 'google':
          final client = await container.read(
            asyncGeminiServiceProvider.future,
          );
          if (client == null) {
            throw StateError('AI transfer client unavailable');
          }
          admission = client.consentAdmission;
          route = client.transferRoute;
        case 'selfHosted':
          // Self-hosted model ids are `endpointId/modelId`.
          final endpointSeparator = modelId.indexOf('/');
          if (endpointSeparator < 1) {
            throw StateError('AI transfer endpoint unavailable');
          }
          final client = await container.read(
            selfHostedServiceProvider(
              modelId.substring(0, endpointSeparator),
            ).future,
          );
          if (client == null) {
            throw StateError('AI transfer client unavailable');
          }
          admission = client.consentAdmission;
          route = client.transferRoute;
        default:
          throw StateError('AI transfer provider unavailable');
      }
      if (admission == null || !current()) {
        throw StateError('AI transfer authority unavailable');
      }
      await admission.requireCurrent();
      final scope = route.scope(request.purpose, request.data);
      if (!seen.add(scope.fingerprint)) continue;
      if (await admission.service.allowsTransfer(scope)) continue;
      if (!current()) throw StateError('AI transfer review context changed');
      entries.add(
        AiTransferReviewEntry(
          route,
          scope,
          admission,
          admission.service.beginReview(scope),
          condition: request.condition,
        ),
      );
    } catch (error) {
      if (!request.optional || !current()) rethrow;
      // Optional helpers remain gated at their own clients. A catalog/key
      // failure must not make an otherwise valid foreground chat unusable.
      reportAiTransferReviewFailure(error, 'optional_ai_transfer_review');
    }
  }
  if (!current()) throw StateError('AI transfer review context changed');
  return AiTransferReviewPlan(List.unmodifiable(entries), current);
}

final aiTransferSavedScopesProvider =
    FutureProvider<List<AiTransferConsentScope>>((ref) async {
      final service = ref.watch(aiTransferConsentServiceProvider);
      return service == null
          ? <AiTransferConsentScope>[]
          : service.savedScopes();
    });

/// A dialog owns the original account and consent service through revocation.
final class AiTransferPermissionSession {
  AiTransferPermissionSession(ProviderContainer container)
    : _container = container,
      _identity = container.read(localDataIdentityProvider),
      _service = container.read(aiTransferConsentServiceProvider);
  final ProviderContainer _container;
  final LocalDataIdentity _identity;
  final AiTransferConsentService? _service;
  bool get isCurrent =>
      _container.read(localDataIdentityProvider) == _identity &&
      identical(_container.read(aiTransferConsentServiceProvider), _service);

  Future<void> revoke({AiTransferConsentScope? scope}) async {
    if (!isCurrent) throw StateError('AI transfer permission context changed');
    final service = _service;
    if (service == null) throw StateError('AI transfer permission unavailable');
    service.invalidatePendingReviews();
    try {
      await service.revoke(scope: scope);
      if (!isCurrent) {
        throw StateError('AI transfer permission context changed');
      }
    } finally {
      if (isCurrent) _container.invalidate(aiTransferSavedScopesProvider);
    }
  }
}

/// Records only the failure category; never provider error bodies or request data.
void reportAiTransferReviewFailure(Object error, String phase) {
  AppLogger.instance.event(
    LogEvents.settingsPersistFailed,
    fields: {
      'phase': LogValue.token(phase),
      'errorRuntimeType': LogValue.errorType(error),
    },
  );
}

/// Capture the owning account lifetime before asynchronous content preparation.
AiTransferConsentOperation? captureAiTransferOperation(
  ProviderContainer container, {
  required LocalDataIdentity expectedIdentity,
}) {
  if (!container.read(aiTransferConsentApplePlatformProvider)) return null;
  if (container.read(localDataIdentityProvider) != expectedIdentity) {
    throw StateError('AI transfer operation identity changed');
  }
  final service = container.read(aiTransferConsentServiceProvider);
  if (service == null) throw StateError('AI transfer operation unavailable');
  return service.beginOperation(expectedIdentity: expectedIdentity);
}

/// Checks the original lifetime without minting authority from a new account.
bool isAiTransferOperationCurrent(
  ProviderContainer container,
  AiTransferConsentOperation? operation,
) {
  if (!container.read(aiTransferConsentApplePlatformProvider)) return true;
  if (operation == null) return false;
  return container
          .read(aiTransferConsentServiceProvider)
          ?.isOperationCurrent(operation) ??
      false;
}

/// Captures a foreground lifetime before routing/budget awaits. Unavailable AI
/// authority does not interfere with independent Hermes transport; local AI
/// preflight must reject the missing ticket before persistence or transfer.
AiTransferConsentOperation? tryCaptureAiTransferOperation(
  ProviderContainer container, {
  required LocalDataIdentity expectedIdentity,
}) {
  try {
    return captureAiTransferOperation(
      container,
      expectedIdentity: expectedIdentity,
    );
    // log-hygiene: ignore reported by reportAiTransferReviewFailure below
  } on StateError catch (error) {
    reportAiTransferReviewFailure(error, 'ai_transfer_operation_unavailable');
    return null;
  }
}
