// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/app_logger.dart';
import '../logging/log_fields.dart';
import '../logging/log_events.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import 'ai_transfer_client_admission.dart';
import 'ai_transfer_consent.dart';
import 'ai_transfer_consent_store.dart';

/// Deliberately independent of subscriptions and test BYOK overrides.
final aiTransferConsentApplePlatformProvider = Provider<bool>(
  (ref) => !kIsWeb && (Platform.isIOS || Platform.isMacOS),
);

/// Native consent storage also retires old gateway grants on every platform.
/// Ordinary AI enforcement remains Apple-only.
/// Kept alive across identity changes so account erasure fences old writers.
final aiTransferConsentStoreProvider = Provider<AiTransferConsentStore?>((ref) {
  if (kIsWeb ||
      !(Platform.isIOS ||
          Platform.isMacOS ||
          Platform.isAndroid ||
          Platform.isWindows ||
          Platform.isLinux)) {
    return null;
  }
  return AiTransferConsentStore(AppleAiTransferConsentPersistence());
});

/// Device-local, account-bound recipient permission and live admission fences.
final aiTransferConsentServiceProvider = Provider<AiTransferConsentService?>((
  ref,
) {
  final store = ref.watch(aiTransferConsentStoreProvider);
  if (store == null) return null;
  final identity = ref.watch(localDataIdentityProvider);
  final barrier = ref.watch(localDataWorkAdmissionBarrierProvider);
  final service = AiTransferConsentService(
    identity: identity,
    store: store,
    identityIsCurrent: () {
      if (!ref.mounted || ref.read(localDataIdentityProvider) != identity) {
        return false;
      }
      try {
        final lease = barrier.acquire(identity);
        lease.release();
        return true;
        // log-hygiene: ignore AiTransferConsentService rejects admission for this false predicate
      } on LocalDataWorkAdmissionException {
        // Admission sees a closed partition as an explicit denied outcome.
        return false;
      }
    },
  );
  service.configure('apple-ai-sharing-v2');
  ref.onDispose(service.close);
  return service;
});

/// Awaited by account erasure; never enumerates or deletes credential records.
Future<void> eraseAiTransferConsentAccount(
  Ref ref,
  LocalDataIdentity identity,
) async {
  final store = ref.read(aiTransferConsentStoreProvider);
  if (store != null) await store.eraseAccount(identity);
}

/// Captures provider lifetime while rereading live credentials before each send.
/// The closure compares credentials in memory only; no value/hash is persisted.
AiTransferClientAdmission? createAiTransferClientAdmission(
  Ref ref,
  Future<bool> Function() credentialIsCurrent,
) {
  if (!ref.watch(aiTransferConsentApplePlatformProvider)) return null;
  final service = ref.watch(aiTransferConsentServiceProvider);
  if (service == null) return null;
  return AiTransferClientAdmission(
    service: service,
    authorityIsCurrent: () async {
      if (!ref.mounted) return false;
      final current = await credentialIsCurrent();
      if (!ref.mounted) return false;
      if (!current) ref.invalidateSelf();
      return current;
    },
  );
}

/// Retires old gateway-only scopes once for the active account at app startup.
final legacyHermesConsentCleanupProvider = FutureProvider.autoDispose
    .family<void, Future<void>?>((ref, ownerDisposed) async {
      final identity = ref.watch(localDataIdentityProvider);
      final store = ref.watch(aiTransferConsentStoreProvider);
      if (store == null) return;
      final disposed = Completer<void>();
      ref.onDispose(() => disposed.complete());
      final cancelled = ownerDisposed == null
          ? disposed.future
          : Future.any<void>([disposed.future, ownerDisposed]);
      final removed = await boundedOr<int>(
        store.purgeLegacyHermes(identity, cancelled: cancelled),
        fallback: -1,
        within: InteractionBudgets.network,
        onFailure: LogEvents.settingsLegacyHermesConsentCleanupTimedOut,
      );
      if (ref.mounted && removed >= 0) {
        AppLogger.instance.event(
          LogEvents.settingsLegacyHermesConsentCleanupOk,
          fields: {'removedCount': LogValue.count(removed)},
        );
      }
    });
