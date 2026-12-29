// SPDX-License-Identifier: MIT
import 'dart:async';

import 'hermes_media_android_export_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart';

import '../../core/database/database_provider.dart';
import '../../core/errors/exceptions.dart';
import '../../services/background/hermes_background_send_provider.dart';
import '../../core/local_data/identity_pinned_reader.dart';
import '../../services/analytics/engagement_analytics_service.dart';
import '../../services/icon_classifier/conversation_icon_classifier.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import 'hermes_media.dart';
import '../e2e/data/e2e_gateway_providers.dart';
import '../e2e/data/e2e_runtime_provider.dart';
import '../../services/hermes/hermes_e2e_runtime.dart';
import '../../services/hermes/hermes_history_import_diagnostics.dart';
import '../../services/hermes/hermes_media_picker.dart';
import '../../services/hermes/hermes_voice_recorder.dart';
import '../../services/hermes/hermes_relay_providers.dart';
import '../../services/file/file_picker_service.dart';
import '../../services/security/app_lock_service.dart';
import 'drift_hermes_messenger_repository.dart';
import 'hermes_management_repository.dart';
import 'hermes_conversation_repository.dart';
import 'hermes_management_visibility.dart';
import 'hermes_interactive_messenger.dart';
import 'hermes_messenger.dart';
import 'hermes_recovery.dart';
import 'hermes_rich_message.dart';
import 'hermes_transcript_export.dart';

export 'hermes_messenger.dart';

/// RAM-only facts bound to the exact local account partition.
final hermesAccountAuthorityProvider = Provider<HermesAccountAuthority>((ref) {
  ref.watch(localDataIdentityProvider);
  return HermesAccountAuthority();
});

/// Existing chats are not urgent; leave cold start to the visible screens.
final hermesIconBackfillStartDelayProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 8),
);

/// Home listens after its first frame and closes the listener on departure.
/// Reading a repository alone must never schedule background maintenance.
final hermesIconBackfillTriggerProvider = Provider.autoDispose<void>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final partition = ref.watch(localDataPartitionControllerProvider);
  if (access != LocalDataPartitionAccess.ready ||
      !partition.isReady ||
      partition.activeIdentity != identity) {
    return;
  }
  var live = true;
  final start = Timer(ref.watch(hermesIconBackfillStartDelayProvider), () {
    if (!live || !ref.mounted) return;
    unawaited(
      ref
          .read(_driftHermesMessengerRepositoryProvider)
          .backfillConversationIcons(callerIsCurrent: () => live),
    );
  });
  void cancel() {
    live = false;
    start.cancel();
  }

  // onCancel runs as soon as Home releases its listener, even when an external
  // ProviderContainer survives the widget tree until test teardown.
  ref.onCancel(cancel);
  ref.onDispose(cancel);
});

final _driftHermesMessengerRepositoryProvider =
    Provider<DriftHermesMessengerRepository>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      ref.watch(localDataPartitionAccessProvider);
      final partition = ref.watch(localDataPartitionControllerProvider);
      final liveRef = ref.read(identityPinnedReaderProvider(identity));
      var live = true;
      ref.onDispose(() => live = false);
      final repository = DriftHermesMessengerRepository(
        ref.watch(databaseProvider),
        accountAuthority: ref.watch(hermesAccountAuthorityProvider),
        reserveOutboxWake: ref.watch(hermesOutboxWakeReservationProvider),
        historyDiagnostics: recordHermesHistoryDiagnostic,
        iconClassifier: ref.watch(conversationIconClassifierProvider),
        iconOwnerIsCurrent: () =>
            live &&
            liveRef.isCurrent &&
            ref.mounted &&
            ref.read(localDataPartitionAccessProvider) ==
                LocalDataPartitionAccess.ready &&
            identical(
              ref.read(localDataPartitionControllerProvider),
              partition,
            ) &&
            partition.isReady &&
            partition.activeIdentity == identity,
        onLocalSendAccepted: () {
          if (!liveRef.isCurrent) return;
          liveRef
              .read(engagementAnalyticsServiceProvider)
              .recordHermesAcceptedDetached();
        },
      );
      return repository;
    });

/// E2E uses the same partition database and conversation/event transaction owner.
final hermesE2eRepositoryProvider = Provider<DriftHermesMessengerRepository>(
  (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
);

final hermesMessengerRepositoryProvider = Provider<HermesMessengerRepository>(
  (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
);

final hermesRichMessengerRepositoryProvider =
    Provider<HermesRichMessengerRepository>(
      (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
    );

final hermesInteractiveMessengerRepositoryProvider =
    Provider<HermesInteractiveMessengerRepository>(
      (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
    );

/// The privacy-safe transcript reader aliases the same messenger repository.
final hermesTranscriptExportReaderProvider =
    Provider<HermesTranscriptExportReader>(
      (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
    );

final hermesRecoveryRepositoryProvider = Provider<HermesRecoveryRepository>(
  (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
);

final hermesManagementCacheRepositoryProvider =
    Provider<HermesManagementCacheRepository>(
      (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
    );

/// The media view aliases the same active messenger repository.
final hermesMediaStorageRepositoryProvider =
    Provider<HermesMediaStorageRepository>(
      (ref) => ref.watch(_driftHermesMessengerRepositoryProvider),
    );

/// Paired Guest gateways keep files in the same isolated SQLCipher workspace.
final hermesMediaVaultProvider = Provider<HermesMediaVaultPort?>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  // Only Guest admission depends on pairing. Account media keeps its owner
  // while unrelated gateway discovery completes or refreshes.
  final paired =
      identity.isGuest &&
      ref.watch(hermesE2eGatewaysProvider).asData?.value.isNotEmpty == true;
  if (!identity.isAuthenticated && !paired) return null;
  var live = true;
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  final exports = ref.watch(localDataExportOperationBarrierProvider);
  bool isCurrent() =>
      live &&
      ref.read(localDataIdentityProvider) == identity &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;
  final vault = identity.isGuest
      ? ref
            .watch(hermesE2eRepositoryProvider)
            .createMediaVault(
              allowGuestE2e: paired,
              identity: identity,
              admission: admission,
              exports: exports,
              isCurrent: isCurrent,
            )
      : ref
            .watch(hermesMediaStorageRepositoryProvider)
            .createMediaVault(
              identity: identity,
              admission: admission,
              exports: exports,
              isCurrent: isCurrent,
            );
  ref.onDispose(() {
    live = false;
    vault.requestStop();
  });
  return vault;
});

/// Local erasure remains authorized after the last Guest pairing is retired.
/// Reuse vault locks and deletion receipts instead of deleting paths directly.
final hermesDeletedConversationMediaCollectorProvider =
    Provider<Future<void> Function()>((ref) {
      final repository = ref.watch(_driftHermesMessengerRepositoryProvider);
      final identity = ref.watch(localDataIdentityProvider);
      final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
      final exports = ref.watch(localDataExportOperationBarrierProvider);
      final generation = admission.graphGeneration;
      return () async {
        if (!await repository.hasUnreferencedMedia()) return;
        final current = ref.read(hermesMediaVaultProvider);
        final vault =
            current ??
            repository.createMediaVault(
              allowGuestE2e: identity.isGuest,
              identity: identity,
              admission: admission,
              exports: exports,
              isCurrent: () =>
                  ref.mounted &&
                  ref.read(localDataIdentityProvider) == identity &&
                  admission.isCurrentGeneration(identity, generation) &&
                  ref.read(localDataPartitionAccessProvider) ==
                      LocalDataPartitionAccess.ready,
            );
        try {
          await vault.collectUnused();
        } finally {
          if (current == null) {
            vault.requestStop();
            await vault.quiesce();
          }
        }
      };
    });

final hermesCachedManagementTopologyProvider =
    StreamProvider.autoDispose<HermesCachedManagementTopology>((ref) {
      final repository = ref.watch(hermesManagementCacheRepositoryProvider);
      final store = ref.watch(hermesE2eGatewayStoreProvider);
      // Retirement changes protected routes, not the retained transcript rows.
      final changes = store.routeChanges.listen((_) {
        if (ref.mounted) ref.invalidateSelf();
      });
      ref.onDispose(changes.cancel);
      return watchHermesManagementVisibility(
        store,
        repository.watchManagementTopology(),
      );
    });

/// The feature exposes ports, keeping platform services out of presentation.
final hermesMediaControlsEnabledProvider = Provider<bool>(
  (ref) =>
      ref.watch(hermesMediaEnabledProvider) ||
      hermesMediaPickingSupportedOn(defaultTargetPlatform) &&
          ref.watch(hermesE2eGatewaysProvider).asData?.value.isNotEmpty == true,
);

final _hermesMediaPickerProvider = Provider<HermesMediaPicker?>((ref) {
  if (!ref.watch(hermesMediaControlsEnabledProvider)) return null;
  final vault = ref.watch(hermesMediaVaultProvider);
  if (vault == null) return null;
  return HermesMediaPicker(
    files: ref.watch(filePickerServiceProvider),
    vault: vault,
    platformInteractions: ref.watch(appLockServiceProvider.notifier),
    androidExport: ref.watch(hermesAndroidMediaExportProvider).value,
  );
});
final hermesMediaPickerProvider = Provider<HermesMediaPickerPort?>(
  (ref) => ref.watch(_hermesMediaPickerProvider),
);
final hermesVoiceRecorderProvider =
    Provider.autoDispose<HermesVoiceRecorderPort?>((ref) {
      if (!hermesVoiceRecordingSupportedOn(defaultTargetPlatform)) return null;
      final picker = ref.watch(_hermesMediaPickerProvider);
      if (picker == null) return null;
      final vault = ref.watch(hermesMediaVaultProvider);
      if (vault == null) return null;
      final recorder = HermesVoiceRecorder(
        vault: vault,
        picker: picker,
        platformInteractions: ref.watch(appLockServiceProvider.notifier),
      );
      ref.onDispose(recorder.cancel);
      return recorder;
    });
final hermesMessageMediaProvider = StreamProvider.autoDispose
    .family<HermesStoredMedia?, int>(
      (ref, messageId) => ref
          .watch(hermesMediaStorageRepositoryProvider)
          .watchMessageMedia(messageId),
    );

/// The bubble's seam to the "not played yet" write.
///
/// Exposed as a plain function so the presentation layer records a playback
/// the same way it reaches the picker and the vault — through one provider —
/// and a test can substitute it without a repository double.
final hermesMarkMediaPlayedProvider =
    Provider<Future<void> Function(HermesMediaAssetVersion)>(
      (ref) =>
          ref.watch(hermesMediaStorageRepositoryProvider).markMediaFirstPlayed,
    );

final hermesPendingMediaProvider = StreamProvider.autoDispose
    .family<List<HermesPendingMediaFile>, int>(
      (ref, conversationId) => ref
          .watch(hermesMediaStorageRepositoryProvider)
          .watchPendingMedia(conversationId),
    );
final hermesPendingMediaActionProvider =
    Provider<
      Future<void> Function(
        HermesPendingMediaFile,
        bool, {
        bool Function()? callerIsCurrent,
      })
    >((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      return (file, decline, {callerIsCurrent}) async {
        void requireCurrent() {
          if (!ref.mounted ||
              ref.read(localDataIdentityProvider) != identity ||
              callerIsCurrent?.call() == false) {
            throw const AsyncOperationCancelledException(
              'media_recipient_retired',
            );
          }
        }

        requireCurrent();
        final pins = await ref.read(hermesE2eGatewayStoreProvider).gateways();
        requireCurrent();
        if (pins.containsKey(file.gatewayId)) {
          final runtime = await ref.read(hermesE2eRuntimeProvider.future);
          requireCurrent();
          await runtime.updateMediaReceipt(
            file,
            decline: decline,
            requireCaller: requireCurrent,
          );
          return;
        }
        final session = await ref.read(hermesRelaySessionProvider.future);
        requireCurrent();
        if (session == null) {
          throw StateError('Media recipient is no longer current');
        }
        if (decline) {
          final declined = await session.declineMediaReceipt(
            gatewayId: file.gatewayId,
            receiptId: file.receiptId,
            transferFence: file.transferFence,
          );
          if (!declined) {
            throw StateError('Original media receipt is no longer current');
          }
        } else {
          final requested = await session.requestRecipientHistory(
            gatewayId: file.gatewayId,
            receiptId: file.receiptId,
            transferFence: file.transferFence,
            assetVersion: file.asset.version,
            callerIsCurrent: () {
              requireCurrent();
              return true;
            },
          );
          if (!requested) {
            throw StateError('Original media receipt is no longer current');
          }
        }
      };
    });

/// Optional durable conversation support of the active messenger, including overrides.
final hermesMessengerConversationsProvider =
    Provider<HermesConversationRepository?>((ref) {
      final repository = ref.watch(hermesMessengerRepositoryProvider);
      return repository is HermesConversationRepository
          ? repository as HermesConversationRepository
          : null;
    });
