// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/storage/secure_storage_provider.dart';
import '../domain/model_access_choice.dart';
import '../../e2e/data/agent_credentials_provider.dart';
import 'secure_byoc_model_access_store.dart';

/// BYOC and agent management share the same local evidence, including on reopen.
String modelEvidenceStorageId(String gatewayId) =>
    RegExp(r'^gw-byoc-[a-f0-9]{32}$').hasMatch(gatewayId)
    ? gatewayId.substring('gw-byoc-'.length)
    : gatewayId;

final modelAccessEvidenceStoreProvider = Provider<ByocModelAccessStore>((ref) {
  ref.watch(localDataIdentityProvider);
  return SecureByocModelAccessStore(ref.watch(secureStorageProvider));
});

final modelAccessEvidenceProvider = FutureProvider.autoDispose
    .family<ModelAccessChoice?, String>((ref, gatewayId) async {
      final watch = Stopwatch()..start();
      _evidenceLog('started', 'model_evidence_read');
      try {
        final store = ref.watch(modelAccessEvidenceStoreProvider);
        final value = await store.read(modelEvidenceStorageId(gatewayId));
        _evidenceLog(
          'ok',
          'model_evidence_read',
          elapsed: watch.elapsed,
          choice: value,
        );
        return value;
      } on Object catch (error) {
        _evidenceLog('failed', 'model_evidence_read', error: error);
        rethrow;
      }
    });

final modelAccessEvidenceWriterProvider =
    Provider.family<ModelAccessEvidenceWriter, String>((ref, gatewayId) {
      final identity = ref.watch(localDataIdentityProvider);
      return ModelAccessEvidenceWriter(
        store: ref.watch(modelAccessEvidenceStoreProvider),
        storageId: modelEvidenceStorageId(gatewayId),
        requireCurrent: () {
          if (!ref.mounted ||
              ref.read(localDataIdentityProvider) != identity ||
              ref.read(localDataPartitionAccessProvider) !=
                  LocalDataPartitionAccess.ready) {
            throw StateError('Model evidence owner retired');
          }
        },
        onChanged: () {
          if (ref.mounted && ref.read(localDataIdentityProvider) == identity) {
            ref.invalidate(modelAccessEvidenceProvider(gatewayId));
          }
        },
      );
    });

/// Serializes fresh verification evidence with explicit corrections. Chat
/// messages never prove that inference used the current credentials and route.
class ModelAccessEvidenceWriter {
  ModelAccessEvidenceWriter({
    required this.store,
    required this.storageId,
    required this.requireCurrent,
    required this.onChanged,
  });
  final ByocModelAccessStore store;
  final String storageId;
  final void Function() requireCurrent;
  final void Function() onChanged;
  Future<void> _tail = Future.value();

  Future<void> _run(String operation, Future<void> Function() action) {
    final result = _tail.then((_) async {
      final watch = Stopwatch()..start();
      _evidenceLog('started', operation);
      try {
        requireCurrent();
        await action();
        requireCurrent();
        onChanged();
        _evidenceLog('ok', operation, elapsed: watch.elapsed);
      } on Object catch (error) {
        _evidenceLog('failed', operation, error: error, elapsed: watch.elapsed);
        rethrow;
      }
    });
    // The operation above owns diagnostics; a failed write cannot poison the
    // queue or prevent the next explicit correction.
    _tail = result.then<void>(
      (_) {},
      // log-hygiene: ignore _run reports the original operation above.
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  Future<void> save(ModelAccessChoice choice) =>
      _run('model_evidence_save', () => store.save(storageId, choice));

  DateTime? _lastVerificationAt;

  /// The writer survives chat disposal, sharing admission across this agent's
  /// chats. Failed/unknown attempts also consume the ten-minute budget.
  Future<void> verifyOnChatOpen(
    HermesAgentCredentialsClient client, {
    DateTime? at,
  }) {
    final now = at ?? DateTime.now().toUtc();
    if (_lastVerificationAt != null &&
        now.difference(_lastVerificationAt!) < const Duration(minutes: 10)) {
      return Future.value();
    }
    _lastVerificationAt = now;
    return _run('model_evidence_verify', () async {
      final choice = await store.read(storageId);
      requireCurrent();
      if (choice == null || choice.deliveryState == ModelAccessState.verified) {
        return;
      }
      if (choice.lastReverifiedAt != null &&
          now.difference(choice.lastReverifiedAt!) <
              const Duration(minutes: 10)) {
        return;
      }
      // Persist admission before the bounded network call, so an app restart
      // or a lost verification reply cannot cause an immediate second probe.
      final admitted = choice.withReverificationAt(now);
      await store.save(storageId, admitted);
      requireCurrent();
      final result = await client.verify(
        requestId: newAgentCredentialsRequestId(),
      );
      final status = await client.status();
      requireCurrent();
      // A route or key changed while the probe was in flight. Keep the warning
      // until a fresh probe establishes evidence for that exact revision.
      if (result.credentialRevision == null ||
          result.credentialRevision != status.credentialRevision ||
          result.provider != status.defaultProvider ||
          result.model != status.defaultModel) {
        _evidenceLog(
          'degraded',
          'model_evidence_revision_changed',
          error: StateError('Verification revision changed'),
        );
        return;
      }
      final verified = result.state == AgentVerificationState.verified;
      final updated = admitted.complete(
        state: verified
            ? ModelAccessState.verified
            : ModelAccessState.savedUnverified,
        reason: result.state.wire,
        effectiveProvider: result.provider,
        effectiveModel: result.model,
        revision: result.credentialRevision,
      );
      await store.save(storageId, updated);
      _evidenceLog(
        verified ? 'ok' : 'degraded',
        'model_evidence_verify_result',
        choice: updated,
      );
    });
  }
}

void _evidenceLog(
  String outcome,
  String operation, {
  Object? error,
  Duration? elapsed,
  ModelAccessChoice? choice,
}) => AppLogger.instance.event(
  outcome == 'started'
      ? LogEvents.apiAgentCredentialsStarted
      : outcome == 'ok'
      ? LogEvents.apiAgentCredentialsOk
      : outcome == 'degraded'
      ? LogEvents.apiAgentCredentialsDegraded
      : outcome == 'timedOut'
      ? LogEvents.apiAgentCredentialsTimedOut
      : agentCredentialsFailureEvent(error),
  fields: {
    'operation': LogValue.token(operation),
    if (elapsed != null) 'durationMs': LogValue.elapsed(elapsed),
    if (choice != null) ...{
      'state': LogValue.name(choice.deliveryState),
      'reason': LogValue.token(choice.verificationReasonToken),
    },
    if (error != null)
      ...failureReasonFields(error, fallbackCode: AppErrorCode.asyncReadFailed),
  },
);
